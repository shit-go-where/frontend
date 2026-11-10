import { NextResponse, type NextRequest } from "next/server";

/**
 * Tells the API who the phone is. The API only ever sees this server as its caller (the /api rewrite is a
 * proxy hop, and Vercel overwrites X-Forwarded-For on such requests), so without this its per-IP limits
 * would throttle all signed-out people together.
 *
 * With API_PROXY_SECRET set (server-only, never NEXT_PUBLIC_; the same value as on the API), /api/*
 * is rewritten here, to the same destination as the next.config.ts rewrite, with two request headers
 * the API trusts only alongside the secret:
 *   x-sgw-proxy-secret  the shared secret
 *   x-sgw-client-ip     the visitor's address as this server's own ingress reported it (below)
 * Without the secret this does nothing and the next.config.ts rewrite handles /api as before.
 * /ingest (analytics) and /monitoring (Sentry error reports) are not matched.
 */
const API_ORIGIN = (process.env.API_ORIGIN ?? "http://localhost:4000").replace(/\/+$/, "");

/**
 * Which header to believe depends on what stands in front of this server (same switch as the API's):
 * - TRUSTED_INGRESS=cloudflare (the container behind a Cloudflare Tunnel, deploy/vm/): only
 *   CF-Connecting-IP, which Cloudflare sets and overwrites. X-Forwarded-For is not safe there:
 *   Cloudflare appends to whatever the caller sent, so its first entry is the caller's to choose.
 * - otherwise (Vercel): x-real-ip, else the first X-Forwarded-For entry, both set by Vercel's edge.
 */
function clientIp(req: NextRequest): string {
  if (process.env.TRUSTED_INGRESS === "cloudflare") {
    // Never omit it: a verified request without a client IP is treated by the API as a server render.
    return req.headers.get("cf-connecting-ip")?.trim() || "unknown";
  }
  const real = req.headers.get("x-real-ip")?.trim();
  if (real) return real;
  const first = req.headers.get("x-forwarded-for")?.split(",")[0]?.trim();
  // Never omit it: a verified request without a client IP is treated by the API as a server render.
  return first || "unknown";
}

export function proxy(request: NextRequest) {
  const secret = process.env.API_PROXY_SECRET;
  if (!secret) return NextResponse.next();

  const { pathname, search } = request.nextUrl;
  const destination = new URL(`${API_ORIGIN}${pathname.replace(/^\/api(?=\/|$)/, "")}${search}`);

  const headers = new Headers(request.headers);
  // Whatever the browser sent under these names is replaced, never passed on.
  headers.set("x-sgw-proxy-secret", secret);
  headers.set("x-sgw-client-ip", clientIp(request));
  return NextResponse.rewrite(destination, { request: { headers } });
}

export const config = {
  matcher: "/api/:path*",
};
