// Pure Web Crypto Aliyun OSS Signature V4 presigned URL generator (zero dependencies, workerd + Node compatible).

const encoder = new TextEncoder();

function encodeRFC3986(value) {
  return encodeURIComponent(value).replace(/[!'()*]/g, ch => `%${ch.charCodeAt(0).toString(16).toUpperCase()}`);
}

function encodeObjectKey(key) {
  return key.split('/').map(encodeRFC3986).join('/');
}

function toHex(buffer) {
  const bytes = new Uint8Array(buffer);
  let out = '';
  for (let i = 0; i < bytes.length; i++) {
    out += bytes[i].toString(16).padStart(2, '0');
  }
  return out;
}

async function sha256Hex(text) {
  const digest = await crypto.subtle.digest('SHA-256', encoder.encode(text));
  return toHex(digest);
}

async function hmacSha256(keyBytes, message) {
  const cryptoKey = await crypto.subtle.importKey(
    'raw',
    keyBytes,
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  return new Uint8Array(await crypto.subtle.sign('HMAC', cryptoKey, encoder.encode(message)));
}

function formatUtcTimestamps(date) {
  const pad = n => String(n).padStart(2, '0');
  const y = date.getUTCFullYear();
  const m = pad(date.getUTCMonth() + 1);
  const d = pad(date.getUTCDate());
  const hh = pad(date.getUTCHours());
  const mm = pad(date.getUTCMinutes());
  const ss = pad(date.getUTCSeconds());
  return {
    dateStamp: `${y}${m}${d}`,
    isoDate: `${y}${m}${d}T${hh}${mm}${ss}Z`,
  };
}

/**
 * Generates an Aliyun OSS Signature V4 presigned URL for a private bucket object.
 * Clients (Sparkle / NSURLSession / curl) can send arbitrary `Range` headers against the signed URL.
 */
export async function signAliyunOSSV4Url({
  method = 'GET',
  bucket,
  region,
  key,
  accessKeyId,
  accessKeySecret,
  expiresSeconds = 900,
  now = new Date(),
}) {
  const upperMethod = String(method).toUpperCase();
  const cleanKey = String(key).replace(/^\/+/, '');
  const encodedKey = encodeObjectKey(cleanKey);
  const host = `${bucket}.oss-${region}.aliyuncs.com`;
  const { dateStamp, isoDate } = formatUtcTimestamps(now);
  const scope = `${dateStamp}/${region}/oss/aliyun_v4_request`;

  const queryEntries = [
    ['x-oss-credential', `${accessKeyId}/${scope}`],
    ['x-oss-date', isoDate],
    ['x-oss-expires', String(expiresSeconds)],
    ['x-oss-signature-version', 'OSS4-HMAC-SHA256'],
  ];
  const canonicalQuery = queryEntries
    .map(([k, v]) => `${encodeRFC3986(k)}=${encodeRFC3986(v)}`)
    .sort()
    .join('&');

  const canonicalUri = `/${bucket}/${encodedKey}`;
  // Per Aliyun OSS V4 presigned URL spec, CanonicalHeaders and AdditionalHeaders are empty
  // when `x-oss-additional-headers` is omitted, allowing arbitrary client `Range` headers.
  const canonicalRequest = [
    upperMethod,
    canonicalUri,
    canonicalQuery,
    '',
    '',
    'UNSIGNED-PAYLOAD',
  ].join('\n');

  const hashedCanonical = await sha256Hex(canonicalRequest);
  const stringToSign = ['OSS4-HMAC-SHA256', isoDate, scope, hashedCanonical].join('\n');

  const kDate = await hmacSha256(encoder.encode(`aliyun_v4${accessKeySecret}`), dateStamp);
  const kRegion = await hmacSha256(kDate, region);
  const kService = await hmacSha256(kRegion, 'oss');
  const kSigning = await hmacSha256(kService, 'aliyun_v4_request');
  const signature = toHex(await hmacSha256(kSigning, stringToSign));

  return `https://${host}/${encodedKey}?${canonicalQuery}&x-oss-signature=${signature}`;
}
