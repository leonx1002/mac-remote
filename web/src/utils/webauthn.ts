export function isWebAuthnSupported(): boolean {
  return (
    typeof window !== 'undefined' &&
    window.isSecureContext &&
    typeof navigator.credentials?.create === 'function' &&
    typeof navigator.credentials?.get === 'function' &&
    typeof window.PublicKeyCredential !== 'undefined'
  );
}

export function base64UrlToUint8Array(b64u: string): Uint8Array {
  const padded = b64u.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (b64u.length % 4)) % 4);
  const bin = atob(padded);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) {
    bytes[i] = bin.charCodeAt(i);
  }
  return bytes;
}

export function arrayBufferToBase64Url(buf: ArrayBuffer): string {
  const bytes = new Uint8Array(buf);
  let bin = '';
  for (let i = 0; i < bytes.length; i++) {
    bin += String.fromCharCode(bytes[i]);
  }
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=/g, '');
}

interface RawCreationOptions {
  challenge: string;
  rp: PublicKeyCredentialRpEntity;
  user: { id: string; name: string; displayName: string };
  pubKeyCredParams: PublicKeyCredentialParameters[];
  timeout?: number;
  attestation?: AttestationConveyancePreference;
  excludeCredentials?: Array<{ type: 'public-key'; id: string; transports?: AuthenticatorTransport[] }>;
  authenticatorSelection?: AuthenticatorSelectionCriteria;
}

interface RawRequestOptions {
  challenge: string;
  rpId: string;
  timeout?: number;
  userVerification?: UserVerificationRequirement;
  allowCredentials?: Array<{ type: 'public-key'; id: string; transports?: AuthenticatorTransport[] }>;
}

export async function performPasskeyRegistration(raw: RawCreationOptions, label: string) {
  const publicKey: PublicKeyCredentialCreationOptions = {
    challenge: base64UrlToUint8Array(raw.challenge) as BufferSource,
    rp: raw.rp,
    user: {
      id: base64UrlToUint8Array(raw.user.id) as BufferSource,
      name: raw.user.name,
      displayName: raw.user.displayName,
    },
    pubKeyCredParams: raw.pubKeyCredParams,
    timeout: raw.timeout ?? 120000,
    attestation: raw.attestation ?? 'none',
    authenticatorSelection: raw.authenticatorSelection ?? {
      residentKey: 'preferred',
      userVerification: 'required',
    },
    excludeCredentials: (raw.excludeCredentials || []).map((c) => ({
      type: 'public-key',
      id: base64UrlToUint8Array(c.id) as BufferSource,
      transports: c.transports,
    })),
  };

  const cred = (await navigator.credentials.create({ publicKey })) as PublicKeyCredential | null;
  if (!cred) throw new Error('Passkey-Erstellung abgebrochen.');

  const resp = cred.response as AuthenticatorAttestationResponse;
  const transports = typeof resp.getTransports === 'function' ? resp.getTransports() : ['hybrid', 'internal'];

  return {
    id: cred.id,
    label,
    transports,
    response: {
      clientDataJSON: arrayBufferToBase64Url(resp.clientDataJSON),
      attestationObject: arrayBufferToBase64Url(resp.attestationObject),
    },
  };
}

export async function performPasskeyLogin(raw: RawRequestOptions) {
  const publicKey: PublicKeyCredentialRequestOptions = {
    challenge: base64UrlToUint8Array(raw.challenge) as BufferSource,
    rpId: raw.rpId,
    timeout: raw.timeout ?? 120000,
    userVerification: raw.userVerification ?? 'required',
    allowCredentials: (raw.allowCredentials || []).map((c) => ({
      type: 'public-key',
      id: base64UrlToUint8Array(c.id) as BufferSource,
      transports: c.transports,
    })),
  };

  const cred = (await navigator.credentials.get({ publicKey })) as PublicKeyCredential | null;
  if (!cred) throw new Error('Passkey-Bestätigung abgebrochen.');

  const resp = cred.response as AuthenticatorAssertionResponse;
  return {
    id: cred.id,
    response: {
      clientDataJSON: arrayBufferToBase64Url(resp.clientDataJSON),
      authenticatorData: arrayBufferToBase64Url(resp.authenticatorData),
      signature: arrayBufferToBase64Url(resp.signature),
      userHandle: resp.userHandle ? arrayBufferToBase64Url(resp.userHandle) : null,
    },
  };
}
