type SignedMedia = { url: string; expires_at: string };

function signedStorageExpiry(signedUrl: string): number | null {
  try {
    const token = new URL(signedUrl).searchParams.get("token")?.split(".");
    if (token?.length !== 3) return null;
    const { exp } = JSON.parse(atob(token[1].replace(/-/g, "+").replace(/_/g, "/")));
    return Number.isSafeInteger(exp) && exp > 0 ? exp * 1000 : null;
  } catch {
    return null;
  }
}

export async function signTimedMedia(
  deadline: number,
  maximumTtl: number,
  sign: (ttl: number) => Promise<string | null>,
  now = Date.now,
): Promise<SignedMedia | null> {
  if (!Number.isFinite(deadline) || !Number.isSafeInteger(maximumTtl)) return null;
  let limit = maximumTtl;
  for (let attempt = 0; attempt < 2; attempt++) {
    const ttl = Math.min(limit, Math.floor((deadline - now()) / 1000));
    if (ttl < 1) return null;
    const url = await sign(ttl);
    if (!url) return null;
    const expiry = signedStorageExpiry(url);
    if (expiry === null || expiry <= now()) return null;
    if (expiry <= deadline) return { url, expires_at: new Date(expiry).toISOString() };

    // Never release an overshooting token: the signer may have crossed a second boundary.
    limit = ttl - Math.ceil((expiry - deadline) / 1000);
  }
  return null;
}
