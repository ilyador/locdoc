import { useEffect, useState } from "react";
import { api, ApiError } from "./api";

type Remote<T> = {
  url: string | null;
  revision: number | string;
  loading: boolean;
  data?: T;
  error?: string;
  status?: number;
};
// The response carries its request identity. During a URL change, data from
// the previous request is never exposed, even before effect cleanup runs.
export function useRemote<T>(
  url: string | null,
  revision: number | string = 0,
  read: (
    url: string,
    init: RequestInit,
    preview: (data: T) => void,
  ) => Promise<T> = api<T>,
): Remote<T> {
  const [result, setResult] = useState<Remote<T>>({
    url,
    revision,
    loading: !!url,
  });
  useEffect(() => {
    if (!url) {
      setResult({ url, revision, loading: false });
      return;
    }
    const request = new AbortController();
    const identity = { url, revision };
    setResult({ ...identity, loading: true });
    const preview = (data: T) => {
      if (!request.signal.aborted)
        setResult((current) =>
          current.loading &&
          current.url === url &&
          current.revision === revision
            ? { ...current, data }
            : current,
        );
    };
    void read(url, { signal: request.signal }, preview)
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
  }, [url, revision, read]);
  return result.url === url && result.revision === revision
    ? result
    : { url, revision, loading: !!url };
}
