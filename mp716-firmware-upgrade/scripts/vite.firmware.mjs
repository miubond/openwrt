import webConfig from '../web/vite.config.ts'

export default function firmwareConfig(env) {
  const config = webConfig(env)
  // The native UI uses the Composition API and no global i18n components or directives.
  return {
    ...config,
    define: {
      ...config.define,
      __VUE_I18N_LEGACY_API__: false,
      __VUE_I18N_FULL_INSTALL__: false,
    },
  }
}
