// /api/directorio/{request-code,verify-code,logout,profile,photo,remove}: sign-in and the profile editor.
// labolsa.mx's server calls profile, photo and remove too, for its own signed-in users (partnerEmail).
import { HttpError, backendReady, json, partnerEmail, sameOrigin, sessionEmail } from '@/lib/server/core';
import { handleDirectory } from '@/lib/server/directory';

export const dynamic = 'force-dynamic';

async function handle(req: Request, { params }: { params: Promise<{ action: string }> }) {
  const { action } = await params;
  try {
    if (!backendReady()) throw new HttpError(503, 'unavailable');
    const partner = partnerEmail(req);
    if (!partner && req.method !== 'GET' && !sameOrigin(req)) throw new HttpError(403, 'forbidden');
    return await handleDirectory(action, req, partner ?? sessionEmail(req));
  } catch (err) {
    if (err instanceof HttpError) return json({ ok: false, reason: err.reason }, err.status);
    console.error('directory api failed', action, err);
    return json({ ok: false, reason: 'unavailable' }, 503);
  }
}

export { handle as GET, handle as POST, handle as DELETE };
