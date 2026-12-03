export function isAuthReturn(search: string, hash: string) {
  const query = new URLSearchParams(search);
  const fragment = new URLSearchParams(hash.replace(/^#/, ""));
  return (
    query.has("code") ||
    query.has("error") ||
    query.has("error_code") ||
    fragment.has("error") ||
    fragment.has("error_code") ||
    fragment.has("access_token") ||
    fragment.has("refresh_token")
  );
}
