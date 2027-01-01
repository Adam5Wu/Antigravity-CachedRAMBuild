import { observeThemeScheme } from '../../shared/ui/themeSync.js';
import { createTwoClickButtonManager } from '../../shared/ui/twoClickArm.js';
import { createStateContext } from './ui/state.js';
import { createDockController } from './ui/dock.js';
import { createModalsController } from './ui/modals.js';
import { createSettingsController } from './ui/settings.js';
import { createRenderController } from './ui/render.js';
import { createEventsController } from './ui/events.js';

export function bootCrbUi(env = globalThis) {
  const themeObserver = observeThemeScheme(env);
  const state = createStateContext(env, { createTwoClickButtonManager });
  const dock = createDockController(state, env);
  const modals = createModalsController(state, dock);
  const settings = createSettingsController(state, dock, modals);
  const render = createRenderController(state, dock, modals, settings);

  dock.bindCallbacks({
    recomputeSettingsDirtyUi: settings.recomputeSettingsDirtyUi,
    applySnapshot: render.applySnapshot,
    setRebuildConfirmOpen: modals.setRebuildConfirmOpen,
    openAimTrustModal: modals.openAimTrustModal,
    openRebuildModalForSettings: modals.openRebuildModalForSettings,
  });
  modals.bindCallbacks({ collectSettingsPayload: settings.collectSettingsPayload });

  const events = createEventsController({ state, dock, modals, settings, render }, env);
  events.init();

  return {
    ui: state.ui,
    applySnapshot: render.applySnapshot,
    openAimTrustModal: modals.openAimTrustModal,
    showCompactSuccessNotice: dock.showCompactSuccessNotice,
    hasActiveVolumeLock: modals.hasActiveVolumeLock,
    destroy: () => {
      themeObserver?.disconnect?.();
      events.destroy();
      state.destroy();
    },
  };
}

export const crbUi = typeof document !== 'undefined' ? bootCrbUi(globalThis) : null;
