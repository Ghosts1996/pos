package ru.zalpos.evotor;

import android.app.Activity;
import android.content.Context;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;

import androidx.annotation.NonNull;

import org.json.JSONArray;
import org.json.JSONObject;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.embedding.engine.plugins.activity.ActivityAware;
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import ru.evotor.devices.commons.Constants;
import ru.evotor.devices.commons.DeviceServiceConnector;
import ru.evotor.devices.commons.printer.PrinterDocument;
import ru.evotor.devices.commons.printer.printable.PrintableImage;
import ru.evotor.framework.component.PaymentPerformer;
import ru.evotor.framework.core.Error;
import ru.evotor.framework.core.IntegrationManagerCallback;
import ru.evotor.framework.core.IntegrationManagerFuture;
import ru.evotor.framework.core.action.command.print_receipt_command.PrintPaybackReceiptCommand;
import ru.evotor.framework.core.action.command.print_receipt_command.PrintReceiptCommandResult;
import ru.evotor.framework.core.action.command.print_receipt_command.PrintSellReceiptCommand;
import ru.evotor.framework.core.action.command.print_z_report_command.PrintZReportCommand;
import ru.evotor.framework.payment.PaymentSystem;
import ru.evotor.framework.payment.PaymentType;
import ru.evotor.framework.receipt.Measure;
import ru.evotor.framework.receipt.Payment;
import ru.evotor.framework.receipt.Position;
import ru.evotor.framework.receipt.PrintGroup;
import ru.evotor.framework.receipt.Receipt;
import ru.evotor.framework.receipt.TaxNumber;
import ru.evotor.framework.receipt.position.SettlementMethod;

/**
 * Встроенная касса (ККТ) и принтер смарт-терминала Эвотор для кассы ZalPOS.
 *
 * Канал zalpos/evotor:
 *  - isEvotor → bool: это терминал Эвотор (есть его служба кассы);
 *  - printerWidth → int: ширина печати в точках;
 *  - printImage {png} → печать картинки (бегунки, предчек, отчёты — касса
 *    рисует их сама, как для любого принтера «картинкой»);
 *  - sell / payback {json} → фискальный чек продажи / возврата командами
 *    Эвотора PrintSellReceiptCommand / PrintPaybackReceiptCommand;
 *  - zReport → закрыть смену встроенной ККТ.
 *
 * На обычном телефоне Эвотора нет: isEvotor = false, остальное — ошибка
 * NOT_EVOTOR (касса этого не вызывает).
 */
public class ZalEvotorPlugin implements FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware {
    private static final String CHANNEL = "zalpos/evotor";
    private static final String CASH_ID = "ru.evotor.paymentSystem.cash.base";
    private static final String CARD_ID = "ru.evotor.paymentSystem.cashless.base";

    private MethodChannel channel;
    private Context appContext;
    private Activity activity;
    private final ExecutorService io = Executors.newSingleThreadExecutor();
    private final Handler main = new Handler(Looper.getMainLooper());
    private boolean devicesStarted = false;

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        appContext = binding.getApplicationContext();
        channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
        channel.setMethodCallHandler(this);
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        if (channel != null) channel.setMethodCallHandler(null);
        channel = null;
    }

    @Override
    public void onAttachedToActivity(@NonNull ActivityPluginBinding binding) {
        activity = binding.getActivity();
    }

    @Override
    public void onDetachedFromActivityForConfigChanges() {
        activity = null;
    }

    @Override
    public void onReattachedToActivityForConfigChanges(@NonNull ActivityPluginBinding binding) {
        activity = binding.getActivity();
    }

    @Override
    public void onDetachedFromActivity() {
        activity = null;
    }

    private Context ctx() {
        return activity != null ? activity : appContext;
    }

    /** Терминал Эвотор: стоит его касса или производитель — Эвотор. */
    private boolean isEvotor() {
        if (appContext == null) return false;
        String m = (Build.MANUFACTURER + " " + Build.BRAND + " " + Build.MODEL).toLowerCase();
        if (m.contains("evotor") || m.contains("эвотор")) return true;
        PackageManager pm = appContext.getPackageManager();
        for (String p : new String[]{"ru.evotor.evotorpos", "ru.evotor.devices", "ru.evotor.launcher"}) {
            try {
                pm.getPackageInfo(p, 0);
                return true;
            } catch (Exception ignored) {
            }
        }
        return false;
    }

    private void startDevices() {
        if (devicesStarted) return;
        devicesStarted = true;
        DeviceServiceConnector.startInitConnections(appContext);
    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        switch (call.method) {
            case "isEvotor":
                result.success(isEvotor());
                return;
            default:
                break;
        }
        if (!isEvotor()) {
            result.error("NOT_EVOTOR", "Это не терминал Эвотор", null);
            return;
        }
        switch (call.method) {
            case "printerWidth":
                startDevices();
                io.execute(() -> {
                    try {
                        int w = DeviceServiceConnector.getPrinterService().getAllowablePixelLineLength(Constants.DEFAULT_DEVICE_INDEX);
                        main.post(() -> result.success(w));
                    } catch (Throwable e) {
                        main.post(() -> result.error("PRINTER", text(e), null));
                    }
                });
                return;
            case "printImage":
                printImage(call.argument("png"), result);
                return;
            case "sell":
            case "payback":
                receipt(call.method.equals("payback"), call.argument("json"), result);
                return;
            case "zReport":
                zReport(result);
                return;
            default:
                result.notImplemented();
        }
    }

    private static String text(Throwable e) {
        String m = e.getMessage();
        return (m == null || m.isEmpty()) ? e.getClass().getSimpleName() : m;
    }

    private void printImage(byte[] png, MethodChannel.Result result) {
        if (png == null || png.length == 0) {
            result.error("ARGS", "Нечего печатать", null);
            return;
        }
        startDevices();
        io.execute(() -> {
            try {
                Bitmap bmp = BitmapFactory.decodeByteArray(png, 0, png.length);
                if (bmp == null) throw new IllegalArgumentException("Картинка не прочиталась");
                // Служба принтера поднимается не сразу после запуска — ждём.
                Throwable last = null;
                for (int i = 0; i < 6; i++) {
                    try {
                        DeviceServiceConnector.getPrinterService().printDocument(
                                Constants.DEFAULT_DEVICE_INDEX, new PrinterDocument(new PrintableImage(bmp)));
                        last = null;
                        break;
                    } catch (Throwable e) {
                        last = e;
                        Thread.sleep(500);
                    }
                }
                if (last != null) throw last;
                main.post(() -> result.success(true));
            } catch (Throwable e) {
                main.post(() -> result.error("PRINTER", text(e), null));
            }
        });
    }

    private static BigDecimal money(double v) {
        return BigDecimal.valueOf(v).setScale(2, RoundingMode.HALF_UP);
    }

    private static TaxNumber vat(String v) {
        switch (v == null ? "" : v) {
            case "vat0":
                return TaxNumber.VAT_0;
            case "vat5":
                return TaxNumber.VAT_5;
            case "vat7":
                return TaxNumber.VAT_7;
            case "vat10":
                return TaxNumber.VAT_10;
            case "vat20":
                // У Эвотора ставка 20 % по-прежнему называется VAT_18.
                return TaxNumber.VAT_18;
            case "vat22":
                return TaxNumber.VAT_22;
            default:
                return TaxNumber.NO_VAT;
        }
    }

    private static Measure measure(String unit) {
        if ("kg".equals(unit)) return new Measure("кг", 3, 11);
        if ("l".equals(unit)) return new Measure("л", 3, 41);
        return new Measure("шт", 0, 0);
    }

    /** Способ расчёта (тег 1214) по коду кассы: 1, 3, 4, 5, 6, 7. */
    private static SettlementMethod method(int code, BigDecimal paidPart) {
        switch (code) {
            case 1:
                return new SettlementMethod.FullPrepayment();
            case 3:
                return new SettlementMethod.AdvancePayment();
            case 5:
                return new SettlementMethod.PartialSettlement(paidPart);
            case 6:
                return new SettlementMethod.Lend();
            case 7:
                return new SettlementMethod.LoanPayment();
            default:
                return new SettlementMethod.FullSettlement();
        }
    }

    private static PaymentPerformer performer(String type) {
        switch (type) {
            case "cash":
                return new PaymentPerformer(new PaymentSystem(PaymentType.CASH, "Наличные", CASH_ID), null, null, null, "Наличные");
            case "prepayment":
                return new PaymentPerformer(new PaymentSystem(PaymentType.ADVANCE, "Аванс", CARD_ID), null, null, null, "Аванс");
            case "credit":
                return new PaymentPerformer(new PaymentSystem(PaymentType.CREDIT, "Кредит", CARD_ID), null, null, null, "Кредит");
            case "other":
                return new PaymentPerformer(new PaymentSystem(PaymentType.COUNTEROFFER, "Встречное предоставление", CARD_ID), null, null, null, "Встречное предоставление");
            default:
                return new PaymentPerformer(new PaymentSystem(PaymentType.ELECTRON, "Банковская карта", CARD_ID), null, null, null, "Банковская карта");
        }
    }

    private void receipt(boolean payback, String json, MethodChannel.Result result) {
        final List<Receipt.PrintReceipt> docs = new ArrayList<>();
        String phone = null, email = null;
        try {
            JSONObject r = new JSONObject(json);
            int code = r.optInt("method", 4);
            double paidShare = r.optDouble("paidShare", 1);
            List<Position> positions = new ArrayList<>();
            JSONArray items = r.getJSONArray("items");
            for (int i = 0; i < items.length(); i++) {
                JSONObject it = items.getJSONObject(i);
                BigDecimal price = money(it.getDouble("price"));
                BigDecimal qty = BigDecimal.valueOf(it.getDouble("qty")).setScale(3, RoundingMode.HALF_UP);
                Position.Builder b = Position.Builder.newInstance(
                        UUID.randomUUID().toString(), null, it.getString("name"), measure(it.optString("unit")), price, qty);
                b.setPriceWithDiscountPosition(price);
                b.setTaxNumber(vat(it.optString("vat")));
                b.setSettlementMethod(method(code, money(it.getDouble("sum") * paidShare)));
                String subject = it.optString("subject");
                if ("service".equals(subject)) b.toService();
                else if ("job".equals(subject)) b.toJob();
                else if ("deposit".equals(subject)) b.toDeposit();
                else if ("excise".equals(subject)) b.setIsExcisable(true);
                String mark = it.optString("mark");
                if (!mark.isEmpty()) b.setMark(mark);
                positions.add(b.build());
            }
            Map<Payment, BigDecimal> payments = new HashMap<>();
            JSONArray pays = r.getJSONArray("payments");
            for (int i = 0; i < pays.length(); i++) {
                JSONObject p = pays.getJSONObject(i);
                BigDecimal sum = money(p.getDouble("sum"));
                if (sum.signum() <= 0) continue;
                PaymentPerformer pf = performer(p.optString("type"));
                Payment pay = new Payment(UUID.randomUUID().toString(), sum, pf.getPaymentSystem(), pf, null, null, null);
                payments.put(pay, sum);
            }
            phone = r.optString("phone", "");
            email = r.optString("email", "");
            if (phone.isEmpty()) phone = null;
            if (email.isEmpty()) email = null;
            PrintGroup group = new PrintGroup(UUID.randomUUID().toString(), PrintGroup.Type.CASH_RECEIPT,
                    null, null, null, null, true, null, null);
            docs.add(new Receipt.PrintReceipt(group, positions, payments, new HashMap<>(), new HashMap<>()));
        } catch (Throwable e) {
            result.error("ARGS", "Чек не собрался: " + text(e), null);
            return;
        }
        final String fPhone = phone, fEmail = email;
        final boolean[] done = {false};
        IntegrationManagerCallback cb = future -> {
            if (done[0]) return;
            done[0] = true;
            try {
                IntegrationManagerFuture.Result res = future.getResult();
                if (res.getType() == IntegrationManagerFuture.Result.Type.OK) {
                    PrintReceiptCommandResult ok = PrintReceiptCommandResult.create(res.getData());
                    Map<String, Object> out = new HashMap<>();
                    out.put("uuid", ok == null ? null : ok.getReceiptUuid());
                    out.put("number", ok == null ? null : ok.getReceiptNumber());
                    result.success(out);
                } else {
                    Error err = res.getError();
                    result.error("EVOTOR_" + (err == null ? 0 : err.getCode()),
                            err == null ? "Эвотор не пробил чек" : err.getMessage(), null);
                }
            } catch (Throwable e) {
                result.error("EVOTOR", text(e), null);
            }
        };
        try {
            if (payback) {
                new PrintPaybackReceiptCommand(docs, null, fPhone, fEmail, BigDecimal.ZERO, null, null, null, null, null)
                        .process(ctx(), cb);
            } else {
                new PrintSellReceiptCommand(docs, null, fPhone, fEmail, BigDecimal.ZERO, null, null, null, null)
                        .process(ctx(), cb);
            }
        } catch (Throwable e) {
            if (!done[0]) {
                done[0] = true;
                result.error("EVOTOR", text(e), null);
            }
        }
    }

    private void zReport(MethodChannel.Result result) {
        final boolean[] done = {false};
        try {
            new PrintZReportCommand(null).process(ctx(), future -> {
                if (done[0]) return;
                done[0] = true;
                try {
                    IntegrationManagerFuture.Result res = future.getResult();
                    if (res.getType() == IntegrationManagerFuture.Result.Type.OK) {
                        result.success(true);
                    } else {
                        Error err = res.getError();
                        result.error("EVOTOR_" + (err == null ? 0 : err.getCode()),
                                err == null ? "Эвотор не закрыл смену" : err.getMessage(), null);
                    }
                } catch (Throwable e) {
                    result.error("EVOTOR", text(e), null);
                }
            });
        } catch (Throwable e) {
            if (!done[0]) {
                done[0] = true;
                result.error("EVOTOR", text(e), null);
            }
        }
    }
}
