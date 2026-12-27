{{flutter_js}}
{{flutter_build_config}}
// Движок и запасные шрифты — только свои: к серверам Google касса не ходит.
const zalConfig = { canvasKitBaseUrl: "canvaskit/", canvasKitVariant: "full", fontFallbackBaseUrl: "fallback/" };
_flutter.loader.load({
  config: zalConfig,
  onEntrypointLoaded: async (init) => {
    try {
      const app = await init.initializeEngine(zalConfig);
      await app.runApp();
      window.zalHost.started();
    } catch (e) {
      window.zalHost.failed(e);
    }
  },
}).catch((e) => window.zalHost.failed(e));
