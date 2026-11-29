import { useEffect, useState } from "react";
import { api, ApiError } from "./api";

type Remote<T> = {
  url: string | null;
  revision: number;
  loading: boolean;
  data?: T;
  error?: string;
  status?: number;
};
// The response carries its request identity. During a URL change, data from
// the previous request is never exposed, even before effect cleanup runs.
export function useRemote<T>(url: string | null, revision = 0): Remote<T> {
  const [result, setResult] = useState<Remote<T>>({ url, revision, loading: !!url });
  useEffect(() => {
    if (!url) return;
    const request = new AbortController();
    const identity = { url, revision };
    setResult({ ...identity, loading: true });
    void api<T>(url, { signal: request.signal })
      .then((data) => {
        if (!request.signal.aborted)
          setResult({ ...identity, loading: false, data });
      })
      .catch((error) => {
        if (!request.signal.aborted)
          setResult({
            ...identity,
            loading: false,
            error: error.message,
            status: error instanceof ApiError ? error.status : undefined,
          });
      });
    return () => request.abort();
  }, [url, revision]);
  return result.url === url && result.revision === revision
    ? result
    : { url, revision, loading: !!url };
}
