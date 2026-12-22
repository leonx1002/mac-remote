import { describe, expect, it } from 'vitest';
import { arrayBufferToBase64Url, base64UrlToUint8Array, isWebAuthnSupported } from './webauthn';

describe('webauthn helpers', () => {
  it('roundtrips bytes through base64url without padding', () => {
    const sample = new Uint8Array([0, 1, 2, 62, 63, 250, 251, 255]);
    const encoded = arrayBufferToBase64Url(sample.buffer);
    expect(encoded).not.toContain('=');
    expect(encoded).not.toContain('+');
    expect(encoded).not.toContain('/');

    const decoded = base64UrlToUint8Array(encoded);
    expect(Array.from(decoded)).toEqual(Array.from(sample));
  });

  it('handles empty buffers cleanly', () => {
    const empty = new Uint8Array([]);
    const encoded = arrayBufferToBase64Url(empty.buffer);
    expect(encoded).toBe('');
    expect(Array.from(base64UrlToUint8Array(encoded))).toEqual([]);
  });

  it('returns boolean for isWebAuthnSupported in node/vitest environment', () => {
    expect(typeof isWebAuthnSupported()).toBe('boolean');
  });
});
