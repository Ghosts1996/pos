package ru.zalpos.usbprinter;

import android.app.Activity;
import android.os.Bundle;

/** Ничего не показывает: нужна, чтобы Android запомнил доступ кассы к принтеру. */
public class UsbAttachActivity extends Activity {
    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        finish();
    }
}
