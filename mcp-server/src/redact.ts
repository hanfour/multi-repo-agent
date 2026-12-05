// Best effort, and a second layer only. The CLI is where a credential is kept
// out of the output: `mra doctor` does not print configured URLs at all. This
// catches the common shapes in whatever else a command or a project's own
// tooling writes, and it cannot catch all of them: a secret in a path segment,
// userinfo that reads as host:port (`https://u:12/SECRET@host`), or a value
// wrapped onto the next line pass through. test/redact.test.ts pins those.
//
// It only ever edits inside a URL token, `scheme://` up to whitespace or a
// quote, so code and prose that merely look like a query string are untouched.

const REDACTED = "[redacted]";

const URL_TOKEN = /([a-z][a-z0-9+.-]*):\/\/([^\s"'<>`]+)/gi;

// Sentence punctuation that follows a URL rather than belonging to it.
const TRAILING_PUNCTUATION = /[).,;]+$/;

// What the text before the last `@` starts with when that `@` is not the end
// of userinfo: a host, an optional numeric port, then the path, query or
// fragment that the `@` sits in.
const HOST_THEN_REST = /^(?:[a-z0-9.-]+|\[[0-9a-f:.]+\])(?::\d+)?[/?#]/i;

// `ssh://git@host`: a user name alone, on a scheme where it is not a token.
const BARE_USER = /^[^:/@?#]+$/;

const SECRET_PARAMS = new Set([
  "token",
  "access_token",
  "id_token",
  "refresh_token",
  "private_token",
  "api_key",
  "apikey",
  "api-key",
  "key",
  "secret",
  "client_secret",
  "password",
  "passwd",
  "pwd",
  "auth",
  "authorization",
  "sig",
  "signature",
  "x-amz-signature",
  "x-amz-credential",
  "x-amz-security-token",
  "x-goog-signature",
  "x-goog-credential",
]);

function decoded(name: string): string {
  try {
    return decodeURIComponent(name);
  } catch {
    return name;
  }
}

function redactUserinfo(scheme: string, rest: string): string {
  const lastAt = rest.lastIndexOf("@");
  if (lastAt < 0) return rest;
  const before = rest.slice(0, lastAt);
  if (HOST_THEN_REST.test(before)) return rest;
  if (!/^https?$/i.test(scheme) && BARE_USER.test(before)) return rest;
  return REDACTED + rest.slice(lastAt);
}

function redactParams(params: string): string {
  return params
    .split("&")
    .map((pair) => {
      const eq = pair.indexOf("=");
      if (eq < 0) return pair;
      const name = pair.slice(0, eq);
      return SECRET_PARAMS.has(decoded(name).toLowerCase()) ? `${name}=${REDACTED}` : pair;
    })
    .join("&");
}

// Query and fragment both: an OAuth redirect carries its token after the `#`.
function redactQueryAndFragment(rest: string): string {
  const start = rest.search(/[?#]/);
  if (start < 0) return rest;
  const head = rest.slice(0, start);
  const tail = rest.slice(start).replace(/([?#])([^?#]*)/g, (_m, mark: string, params: string) =>
    mark + redactParams(params),
  );
  return head + tail;
}

export function redactSecrets(text: string): string {
  return text.replace(URL_TOKEN, (_match, scheme: string, body: string) => {
    const trailing = TRAILING_PUNCTUATION.exec(body)?.[0] ?? "";
    const rest = trailing ? body.slice(0, -trailing.length) : body;
    return `${scheme}://${redactQueryAndFragment(redactUserinfo(scheme, rest))}${trailing}`;
  });
}
