import type { FirmwareVerificationReport } from './types'

type Translate = (key: string) => string

const CODE_KEYS: Record<number, string> = {
  1: 'upgrade.verifyFailedGeneric',
  2: 'upgrade.packageReadFailed',
  3: 'upgrade.formatInvalid',
  4: 'upgrade.formatMagicInvalid',
  5: 'upgrade.formatVersionUnsupported',
  6: 'upgrade.sizeRejected',
  7: 'upgrade.formatInvalid',
  8: 'upgrade.manifestInvalid',
  9: 'upgrade.hashMismatch',
  10: 'upgrade.signatureFailedHint',
  11: 'upgrade.productMismatch',
  12: 'upgrade.hwRevisionMismatch',
  13: 'upgrade.baseFirmwareMismatch',
  14: 'upgrade.signedVersionRejected',
  15: 'upgrade.payloadFormatInvalid',
  16: 'upgrade.payloadFormatInvalid',
  17: 'upgrade.noSpace',
  18: 'upgrade.memoryRejected',
  19: 'upgrade.verifyFailedGeneric',
  20: 'upgrade.busyRejected',
  23: 'upgrade.verifyFailedGeneric',
  24: 'upgrade.flashDisabled',
  27: 'upgrade.formatTruncated',
  28: 'upgrade.formatInvalid',
  29: 'upgrade.manifestInvalid',
}

export function readVerificationReport(value: unknown): FirmwareVerificationReport | null {
  if (!value || typeof value !== 'object') return null
  const report = value as Record<string, unknown>
  if (typeof report.ok !== 'boolean' || typeof report.code !== 'number' ||
      typeof report.signature_checked !== 'boolean' || typeof report.flash_write !== 'boolean') return null
  return report as unknown as FirmwareVerificationReport
}

/** Keep version rejection as a failed overall check, even when the signature is valid. */
export function isSignedVersionRejection(report: FirmwareVerificationReport | null): boolean {
  return report?.ok === false && report.code === 14 && report.signature_checked === true &&
    report.flash_write === false && report.bytes_programmed === 0 && report.erased === false
}

function detailText(report: FirmwareVerificationReport | null, fallback = ''): string {
  return `${report?.detail || ''} ${report?.error || ''} ${fallback || ''}`.trim()
}

function looksTechnicalEnglish(text: string): boolean {
  if (!text) return false
  if (/[\u4e00-\u9fff]/.test(text)) return false
  return /[A-Za-z]{3,}/.test(text)
}

/** Map native verify/apply failures to user-facing upgrade.* i18n keys. Never leave English. */
export function firmwareVerifyFailureKey(
  report: FirmwareVerificationReport | null,
  fallbackMessage = '',
): string {
  if (isSignedVersionRejection(report)) return 'upgrade.signedVersionRejected'

  const code = report?.code
  const detail = detailText(report, fallbackMessage)
  const lower = detail.toLowerCase()

  if (/signing key id does not match|signing key does not match/.test(lower)) {
    return 'upgrade.signatureKeyMismatch'
  }
  if (/ed25519 signature rejected/.test(lower)) return 'upgrade.signatureInvalid'
  if (/uimage|squashfs|lzma|kernel crc|rootfs/.test(lower)) return 'upgrade.payloadFormatInvalid'
  if (/magic is not mp716upd/.test(lower)) return 'upgrade.formatMagicInvalid'
  if (/unsupported format version/.test(lower)) return 'upgrade.formatVersionUnsupported'
  if (/shorter than|truncated|header is short|payload ended early/.test(lower)) {
    return 'upgrade.formatTruncated'
  }
  if (
    /not a valid|section bounds|sections overlap|trailing|header flags|manifest is not|canonical|sysupgrade metadata|openwrt/.test(lower)
  ) {
    if (/manifest|canonical|json|schema|field/.test(lower)) return 'upgrade.manifestInvalid'
    return 'upgrade.formatInvalid'
  }
  if (/not enough free memory|low_memory|meminfo/.test(lower)) return 'upgrade.memoryRejected'
  if (/image product does not match|does not target mp716|product is not mp716/.test(lower)) {
    return 'upgrade.productMismatch'
  }
  if (/hardware revision/.test(lower)) return 'upgrade.hwRevisionMismatch'
  if (/base firmware/.test(lower)) return 'upgrade.baseFirmwareMismatch'
  if (/not newer than the installed/.test(lower)) return 'upgrade.signedVersionRejected'
  if (/hash does not match|payload_sha256|crc does not match/.test(lower)) return 'upgrade.hashMismatch'
  if (/does not leave the mp716 overlay|payload length is not allowed|outside the firmware partition/.test(lower)) {
    return 'upgrade.sizeRejected'
  }
  if (/\bbusy\b/.test(lower)) return 'upgrade.busyRejected'
  if (/flash.?disabled|刷写未/.test(lower)) return 'upgrade.flashDisabled'
  if (/no_space|no space/.test(lower)) return 'upgrade.noSpace'
  if (/cannot be read|cannot create|cannot write|public key/.test(lower)) return 'upgrade.packageReadFailed'

  if (typeof code === 'number') {
    if (code === 10) {
      return /key/.test(lower) ? 'upgrade.signatureKeyMismatch' : 'upgrade.signatureFailedHint'
    }
    if (CODE_KEYS[code]) return CODE_KEYS[code]
  }

  if (report && report.ok === false) return 'upgrade.verifyFailedGeneric'
  if (looksTechnicalEnglish(fallbackMessage) || looksTechnicalEnglish(detail)) {
    return 'upgrade.verifyFailedGeneric'
  }
  return 'upgrade.verifyFailedGeneric'
}

export function explainFirmwareVerifyFailure(
  report: FirmwareVerificationReport | null,
  fallback: string,
  t: Translate,
): string {
  return t(firmwareVerifyFailureKey(report, fallback))
}

/** Client-side package name/type gate before upload. */
export function firmwarePackageNameHint(fileName: string): string | null {
  const name = (fileName || '').trim().toLowerCase()
  if (!name) return 'upgrade.noFile'
  if (/\.(mp716upd|mp7fw)$/.test(name)) return null
  if (/\.(bin|img|tar\.gz|tgz|zip|rar|7z)$/.test(name)) return 'upgrade.formatWrongExtension'
  return 'upgrade.formatPreferMp716upd'
}
