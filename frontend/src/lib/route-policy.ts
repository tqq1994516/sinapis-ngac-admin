import { useCallback, useEffect, useState } from "react";
import { customApi, type RouteManifest } from "./custom-api";
import { getTokens, subscribeTokens } from "./surreal-auth";

/**
 * The frontend has no route table of its own.
 *
 * `GET /auth/routes` returns the manifest the database computes for the current
 * caller from `route_policy` (mode authenticated / platform / tenant_admin /
 * group_admin / ngac) plus the NGAC graph. The router below only renders what
 * came back, so revoking a screen is a single row update, not a redeploy.
 */
const emptyManifest: RouteManifest = { ui: [], api: [] };

let cached: RouteManifest | null = null;
let cachedAt = 0;
let inflight: Promise<RouteManifest> | null = null;
const CACHE_TTL_MS = 60_000;

function resetCache() {
  cached = null;
  cachedAt = 0;
}

export async function loadManifest(force = false): Promise<RouteManifest> {
  if (!getTokens()?.access) {
    resetCache();
    return emptyManifest;
  }
  if (!force && cached && Date.now() - cachedAt < CACHE_TTL_MS) return cached;
  if (!force && inflight) return inflight;

  inflight = customApi
    .routes()
    .then((manifest) => {
      cached = manifest;
      cachedAt = Date.now();
      return manifest;
    })
    .finally(() => {
      inflight = null;
    });
  return inflight;
}

export function clearRoutePolicyCache() {
  resetCache();
}

export interface RoutePolicyState {
  loading: boolean;
  error: string | null;
  manifest: RouteManifest;
  /** True when the database granted this UI key to the current caller. */
  has: (key: string) => boolean;
  reload: () => Promise<void>;
}

export function useRoutePolicy(): RoutePolicyState {
  const [loading, setLoading] = useState(() => Boolean(getTokens()) && !cached);
  const [error, setError] = useState<string | null>(null);
  const [manifest, setManifest] = useState<RouteManifest>(() => cached ?? emptyManifest);

  const load = useCallback(async (force: boolean) => {
    if (!getTokens()?.access) {
      setManifest(emptyManifest);
      setError(null);
      setLoading(false);
      return;
    }
    if (!cached) setLoading(true);
    try {
      const next = await loadManifest(force);
      setManifest(next);
      setError(null);
    } catch (loadError) {
      setManifest(emptyManifest);
      setError(loadError instanceof Error ? loadError.message : String(loadError));
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    // Deferred so the first paint is not blocked by a state update inside the
    // effect body; the subscription below handles token changes from then on.
    const timer = setTimeout(() => void load(false), 0);
    const unsubscribe = subscribeTokens((tokens) => {
      if (!tokens) {
        resetCache();
        setManifest(emptyManifest);
        setError(null);
        setLoading(false);
        return;
      }
      void load(false);
    });
    return () => {
      clearTimeout(timer);
      unsubscribe();
    };
  }, [load]);

  const has = useCallback(
    (key: string) => manifest.ui.some((route) => route.key === key),
    [manifest],
  );

  return {
    loading,
    error,
    manifest,
    has,
    reload: () => load(true),
  };
}
