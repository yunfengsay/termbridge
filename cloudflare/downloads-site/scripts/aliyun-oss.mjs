import { execFileSync } from 'node:child_process';

/**
 * Private Aliyun OSS mirror uploader used during release builds when `TB_ALIYUN_OSS_BUCKET` is set.
 * Bucket stays strictly private; Cloudflare Pages dynamically signs 15-minute V4 presigned GET/HEAD URLs
 * using a dedicated read-only RAM sub-account stored in Cloudflare Pages Secrets.
 */
export function resolveAliyunOSSConfig(env = process.env) {
  const bucket = env.TB_ALIYUN_OSS_BUCKET?.trim();
  if (!bucket) return null;
  if (!/^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$/.test(bucket)) {
    throw new Error(`Invalid TB_ALIYUN_OSS_BUCKET: ${bucket}`);
  }
  const region = (env.TB_ALIYUN_OSS_REGION || 'cn-hangzhou').trim();
  if (!/^[a-z0-9-]+$/.test(region)) {
    throw new Error(`Invalid TB_ALIYUN_OSS_REGION: ${region}`);
  }
  const prefix = (env.TB_ALIYUN_OSS_PREFIX || 'releases').trim().replace(/^\/+|\/+$/g, '');
  const profile = env.TB_ALIYUN_PROFILE?.trim() || null;
  const endpoint = `oss-${region}.aliyuncs.com`;
  return { bucket, region, endpoint, prefix, profile };
}

function aliyunArgs(config, args) {
  const prefix = config.profile ? ['--profile', config.profile] : [];
  return [...prefix, ...args, '--region', config.region, '-e', config.endpoint];
}

export function ensureAliyunOSSBucket(config, exec = execFileSync) {
  const bucketUri = `oss://${config.bucket}`;
  try {
    exec('aliyun', aliyunArgs(config, ['oss', 'stat', bucketUri]), { stdio: 'pipe', encoding: 'utf8' });
    return { created: false };
  } catch (error) {
    const output = `${error.stdout ?? ''}\n${error.stderr ?? ''}\n${error.message ?? ''}`;
    if (!/NoSuchBucket|404/i.test(output)) {
      throw new Error(`Aliyun OSS bucket check failed for ${bucketUri}: ${output.trim()}`);
    }
    exec('aliyun', aliyunArgs(config, ['oss', 'mb', bucketUri, '--acl', 'private']), {
      stdio: 'pipe',
      encoding: 'utf8',
    });
    return { created: true };
  }
}

export async function uploadArtifactToAliyunOSS(config, localPath, artifact, { exec = execFileSync } = {}) {
  const key = [config.prefix, artifact.sha256.slice(0, 12), artifact.file].filter(Boolean).join('/');
  const dest = `oss://${config.bucket}/${key}`;
  const disposition = `attachment; filename="${artifact.file}"`;
  exec('aliyun', aliyunArgs(config, [
    'oss', 'cp', localPath, dest,
    '--force',
    '--meta', `Content-Type:${artifact.type}#Content-Disposition:${disposition}#Cache-Control:private, max-age=31536000, immutable`,
  ]), { stdio: 'pipe', encoding: 'utf8' });

  const statOut = exec('aliyun', aliyunArgs(config, ['oss', 'stat', dest]), { stdio: 'pipe', encoding: 'utf8' });
  const sizeMatch = statOut.match(/Content-Length\s*:\s*(\d+)/i);
  const uploadedSize = sizeMatch ? Number(sizeMatch[1]) : NaN;
  if (uploadedSize !== artifact.size) {
    throw new Error(`Aliyun OSS uploaded size mismatch for ${dest}: expected ${artifact.size}, got ${uploadedSize}`);
  }
  return { bucket: config.bucket, region: config.region, key };
}
