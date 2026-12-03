import { afterEach, expect, it, vi } from 'vitest'
import { DeviceRouterAdapter } from './adapters/device-adapter'
import {
  explainFirmwareVerifyFailure,
  firmwarePackageNameHint,
  firmwareVerifyFailureKey,
  isSignedVersionRejection,
  readVerificationReport,
} from './firmware-verification'

afterEach(() => vi.unstubAllGlobals())

const versionRejection = {
  ok: false,
  code: 14,
  signature_checked: true,
  flash_write: false,
  bytes_programmed: 0,
  erased: false,
  accepted: false,
  firmware_version: '1.0.2',
}

const t = (key: string) => key

it.each([
  [409, 'DEVICE_BUSY', 'DEVICE_BUSY', 'upgrade.busyRejected'],
  [507, 'LOW_MEMORY', 'VALIDATION', 'upgrade.memoryRejected'],
  [507, 'LOW_TMP', 'VALIDATION', 'upgrade.noSpace'],
] as const)('preserves HTTP %i %s when verifying a firmware upload', async (status, code, errorCode, key) => {
  const fetch = vi.fn().mockResolvedValue(new Response(JSON.stringify({ ok: false, code }), { status }))
  vi.stubGlobal('fetch', fetch)
  const adapter = new DeviceRouterAdapter(() => 'test-session')
  const result = await adapter.uploadFirmware(new Blob(['firmware']))
  expect(result).toMatchObject({ ok: false, code: errorCode, messageKey: key })
  expect(fetch).toHaveBeenCalledTimes(1)
})

it('preserves native version rejection and valid-signature evidence without claiming full validation', async () => {
  const fetch = vi.fn().mockResolvedValue(new Response(JSON.stringify({
    ok: false,
    code: 'VALIDATION',
    message: 'image is not newer',
    details: versionRejection,
  }), { status: 400 }))
  vi.stubGlobal('fetch', fetch)
  const result = await new DeviceRouterAdapter(() => 'test-session').uploadFirmware(new Blob(['package']))
  expect(result.ok).toBe(false)
  if (!result.ok) {
    expect(result.details).toEqual(versionRejection)
    expect(isSignedVersionRejection(readVerificationReport(result.details))).toBe(true)
  }
  expect(fetch.mock.calls[0]?.[0]).toBe('/cgi-bin/mp716/system/firmware-package/verify')
})

it('never treats invalid signatures or a reported flash write as a harmless version rejection', () => {
  expect(isSignedVersionRejection({ ...versionRejection, code: 10, signature_checked: false })).toBe(false)
  expect(isSignedVersionRejection({ ...versionRejection, flash_write: true })).toBe(false)
  expect(readVerificationReport({ signature_checked: true })).toBeNull()
})

it('rejects an inconsistent successful HTTP envelope containing a failed native report', async () => {
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(JSON.stringify({
    ok: true,
    data: versionRejection,
  }))))
  const result = await new DeviceRouterAdapter(() => null).uploadFirmware(new Blob())
  expect(result.ok).toBe(false)
})

it('maps verify failures to Chinese i18n keys and never returns English detail', () => {
  expect(firmwareVerifyFailureKey({
    ok: false,
    code: 10,
    signature_checked: false,
    flash_write: false,
    detail: 'signing key id does not match this public key',
  })).toBe('upgrade.signatureKeyMismatch')

  expect(firmwareVerifyFailureKey(null, 'signing key id does not match this public key'))
    .toBe('upgrade.signatureKeyMismatch')

  expect(firmwareVerifyFailureKey({
    ok: false,
    code: 4,
    signature_checked: false,
    flash_write: false,
    detail: 'magic is not MP716UPD',
  })).toBe('upgrade.formatMagicInvalid')

  expect(firmwareVerifyFailureKey({
    ok: false,
    code: 27,
    signature_checked: false,
    flash_write: false,
    detail: 'file is shorter than a header and signature',
  })).toBe('upgrade.formatTruncated')

  expect(firmwareVerifyFailureKey({
    ok: false,
    code: 15,
    signature_checked: true,
    flash_write: false,
    detail: 'uImage magic is missing',
  })).toBe('upgrade.payloadFormatInvalid')

  expect(explainFirmwareVerifyFailure(
    {
      ok: false,
      code: 3,
      signature_checked: false,
      flash_write: false,
      detail: 'section bounds do not match',
    },
    'section bounds do not match',
    t,
  )).toBe('upgrade.formatInvalid')

  expect(explainFirmwareVerifyFailure(null, 'some unknown english verifier text', t))
    .toBe('upgrade.verifyFailedGeneric')
})

it('gates package file names before upload', () => {
  expect(firmwarePackageNameHint('MP716-1.0.18.mp716upd')).toBeNull()
  expect(firmwarePackageNameHint('factory.mp7fw')).toBeNull()
  expect(firmwarePackageNameHint('MP716-1.0.21.bin')).toBeNull()
  expect(firmwarePackageNameHint('web.tar.gz')).toBe('upgrade.formatWrongExtension')
  expect(firmwarePackageNameHint('mystery.dat')).toBe('upgrade.formatPreferMp716upd')
})
