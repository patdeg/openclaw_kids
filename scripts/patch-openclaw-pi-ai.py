#!/usr/bin/env python3
"""
patch-openclaw-pi-ai.py — applied during Dockerfile.openclaw build

Fixes a streaming bug where Demeterics (and some OpenAI-compatible proxies)
return Content-Type: application/json instead of text/event-stream when
stream:true is sent.  The OpenAI Node SDK's SSE iterator yields zero chunks,
so OpenClaw reports `incomplete turn detected: stopReason=stop payloads=0`
and the agent silently produces no response.

The patch does two things:

  (A) Forces non-streaming for the outbound call (params.stream = false) and
      wraps the resulting ChatCompletion in a one-element async iterable, with
      choice.delta synthesized from choice.message so the existing parser has
      a chunk to iterate over.

  (B) Safety net inside the parser: if a chunk arrives with choice.message but
      no choice.delta (e.g. from other OpenAI-compatible proxies that do the
      same thing), synthesize a delta so content + tool_calls are parsed.

Supports two OpenClaw provider layouts:

  Layout V4 (≤ 2026.4.15): provider code lives in the bundled pi-ai sub-package
    /usr/local/lib/node_modules/openclaw/node_modules/@mariozechner/pi-ai/
      dist/providers/openai-completions.js

  Layout V6 (≥ 2026.6.9): pi-ai is gone; providers bundled directly in openclaw
    /usr/local/lib/node_modules/openclaw/dist/openai-completions-<hash>.js
    (hash is content-addressed; we glob for it)

Idempotent — safe to re-run; checks for PATCH markers before modifying.

Root cause + original story: alfred_openclaw commit 5e48c07.
Layout V6 change tracked in openclaw 2026.6.9 release notes.
"""
import sys
import os
import glob


# ─── Layout V6 (≥ 2026.6.9) ──────────────────────────────────────────────────
# Providers are now bundled directly in openclaw/dist/ with a content-addressed
# filename. The real implementation file is ~1100 lines; the re-export stub is
# ~2 lines. We glob for all matches and let try_apply() find the right one.

V6_GLOB = "/usr/local/lib/node_modules/openclaw/dist/openai-completions-*.js"

# Patch A: force non-streaming + synthesize a chunk from the non-streaming response
V6_PATCH_A_MARKER = "PATCH2(pdeglon 2026-06-21)"
V6_PATCH_A_OLD = "\t\t\tconst { data: openaiStream, response } = await client.chat.completions.create(params, requestOptions).withResponse();"
V6_PATCH_A_NEW = """\t\t\t// PATCH2(pdeglon 2026-06-21): Demeterics /chat/completions returns
\t\t\t// application/json, not text/event-stream, so stream:true yields 0 chunks.
\t\t\t// Force non-streaming and synthesize a one-element async iterable whose
\t\t\t// choice.delta is built from choice.message. Existing parser handles it.
\t\t\tparams.stream = false;
\t\t\tdelete params.stream_options;
\t\t\tconst _nsRespObj = await client.chat.completions.create(params, requestOptions).withResponse();
\t\t\tconst _nsCompletion = _nsRespObj.data;
\t\t\tconst response = _nsRespObj.response;
\t\t\tasync function* _synthChunks(r) {
\t\t\t\tif (!r?.choices) return;
\t\t\t\tfor (const c of r.choices) {
\t\t\t\t\tyield {
\t\t\t\t\t\tid: r.id, object: r.object, model: r.model, created: r.created, usage: r.usage,
\t\t\t\t\t\tchoices: [{
\t\t\t\t\t\t\tindex: c.index,
\t\t\t\t\t\t\tdelta: c.message ? {
\t\t\t\t\t\t\t\trole: c.message.role,
\t\t\t\t\t\t\t\tcontent: c.message.content ?? undefined,
\t\t\t\t\t\t\t\ttool_calls: c.message.tool_calls,
\t\t\t\t\t\t\t\treasoning_content: c.message.reasoning_content,
\t\t\t\t\t\t\t\treasoning: c.message.reasoning,
\t\t\t\t\t\t\t\treasoning_details: c.message.reasoning_details,
\t\t\t\t\t\t\t\treasoning_text: c.message.reasoning_text,
\t\t\t\t\t\t\t} : c.delta,
\t\t\t\t\t\t\tfinish_reason: c.finish_reason,
\t\t\t\t\t\t}],
\t\t\t\t\t};
\t\t\t\t}
\t\t\t}
\t\t\tconst openaiStream = _synthChunks(_nsCompletion);"""

# Patch B: parser safety net — synthesize delta from message for non-streaming proxies
V6_PATCH_B_MARKER = "PATCH(pdeglon 2026-06-21): non-streaming proxies"
V6_PATCH_B_OLD = """\t\t\t\tif (choice.finish_reason) {
\t\t\t\t\tconst finishReasonResult = mapStopReason(choice.finish_reason);
\t\t\t\t\toutput.stopReason = finishReasonResult.stopReason;
\t\t\t\t\tif (finishReasonResult.errorMessage) output.errorMessage = finishReasonResult.errorMessage;
\t\t\t\t\thasFinishReason = true;
\t\t\t\t}
\t\t\t\tif (choice.delta) {"""
V6_PATCH_B_NEW = """\t\t\t\tif (choice.finish_reason) {
\t\t\t\t\tconst finishReasonResult = mapStopReason(choice.finish_reason);
\t\t\t\t\toutput.stopReason = finishReasonResult.stopReason;
\t\t\t\t\tif (finishReasonResult.errorMessage) output.errorMessage = finishReasonResult.errorMessage;
\t\t\t\t\thasFinishReason = true;
\t\t\t\t}
\t\t\t\t// PATCH(pdeglon 2026-06-21): non-streaming proxies (e.g. Demeterics) return
\t\t\t\t// choice.message instead of choice.delta. Synthesize a delta so the existing
\t\t\t\t// logic processes content + tool_calls.
\t\t\t\tif (!choice.delta && choice.message) {
\t\t\t\t\tchoice.delta = {
\t\t\t\t\t\tcontent: choice.message.content ?? undefined,
\t\t\t\t\t\ttool_calls: choice.message.tool_calls,
\t\t\t\t\t\treasoning_content: choice.message.reasoning_content,
\t\t\t\t\t\treasoning: choice.message.reasoning,
\t\t\t\t\t\treasoning_text: choice.message.reasoning_text,
\t\t\t\t\t\treasoning_details: choice.message.reasoning_details,
\t\t\t\t\t};
\t\t\t\t}
\t\t\t\tif (choice.delta) {"""

V6_PATCHES = [
    (V6_PATCH_A_MARKER, V6_PATCH_A_OLD, V6_PATCH_A_NEW),
    (V6_PATCH_B_MARKER, V6_PATCH_B_OLD, V6_PATCH_B_NEW),
]


# ─── Layout V4 (≤ 2026.4.15) ──────────────────────────────────────────────────
# Provider code lived inside the bundled @mariozechner/pi-ai sub-package.

V4_PATH = "/usr/local/lib/node_modules/openclaw/node_modules/@mariozechner/pi-ai/dist/providers/openai-completions.js"

V4_PATCH_A_MARKER = "PATCH2(pdeglon 2026-04-18)"
V4_PATCH_A_OLD = "            const openaiStream = await client.chat.completions.create(params, { signal: options?.signal });"
V4_PATCH_A_NEW = """            // PATCH2(pdeglon 2026-04-18): Demeterics /chat/completions returns
            // application/json, not text/event-stream, so stream:true yields 0 chunks.
            // Force non-streaming and synthesize a one-element async iterable whose
            // choice.delta is built from choice.message. Existing parser handles it.
            params.stream = false;
            delete params.stream_options;
            const _nsResp = await client.chat.completions.create(params, { signal: options?.signal });
            async function* _synthChunks(r) {
                if (!r?.choices) return;
                for (const c of r.choices) {
                    yield {
                        id: r.id, object: r.object, model: r.model, created: r.created, usage: r.usage,
                        choices: [{
                            index: c.index,
                            delta: c.message ? {
                                role: c.message.role,
                                content: c.message.content ?? undefined,
                                tool_calls: c.message.tool_calls,
                                reasoning_content: c.message.reasoning_content,
                                reasoning: c.message.reasoning,
                                reasoning_details: c.message.reasoning_details,
                                reasoning_text: c.message.reasoning_text,
                            } : c.delta,
                            finish_reason: c.finish_reason,
                        }],
                    };
                }
            }
            const openaiStream = _synthChunks(_nsResp);"""

V4_PATCH_B_MARKER = "PATCH(pdeglon 2026-04-18): non-streaming proxies"
V4_PATCH_B_OLD = """                if (choice.finish_reason) {
                    const finishReasonResult = mapStopReason(choice.finish_reason);
                    output.stopReason = finishReasonResult.stopReason;
                    if (finishReasonResult.errorMessage) {
                        output.errorMessage = finishReasonResult.errorMessage;
                    }
                }
                if (choice.delta) {"""
V4_PATCH_B_NEW = """                if (choice.finish_reason) {
                    const finishReasonResult = mapStopReason(choice.finish_reason);
                    output.stopReason = finishReasonResult.stopReason;
                    if (finishReasonResult.errorMessage) {
                        output.errorMessage = finishReasonResult.errorMessage;
                    }
                }
                // PATCH(pdeglon 2026-04-18): non-streaming proxies (e.g. Demeterics) return
                // choice.message instead of choice.delta. Synthesize a delta so the existing
                // logic processes content + tool_calls.
                if (!choice.delta && choice.message) {
                    choice.delta = {
                        content: choice.message.content ?? undefined,
                        tool_calls: choice.message.tool_calls,
                        reasoning_content: choice.message.reasoning_content,
                        reasoning: choice.message.reasoning,
                        reasoning_text: choice.message.reasoning_text,
                        reasoning_details: choice.message.reasoning_details,
                    };
                }
                if (choice.delta) {"""

V4_PATCHES = [
    (V4_PATCH_A_MARKER, V4_PATCH_A_OLD, V4_PATCH_A_NEW),
    (V4_PATCH_B_MARKER, V4_PATCH_B_OLD, V4_PATCH_B_NEW),
]


# ─── Patch engine ─────────────────────────────────────────────────────────────

def try_apply(path, patches):
    """
    Try to apply all patches in `patches` to `path`.

    Returns True  — all patches were applied or were already present.
    Returns False — at least one anchor was not found (wrong file or version).
    Exits 1       — an anchor matched more than once (logic error).
    """
    if not os.path.exists(path):
        return False
    s = open(path).read()
    changed = False
    for (marker, old, new) in patches:
        if marker in s:
            print(f"  already applied [{marker.split('(')[0]}] in {os.path.basename(path)}")
            continue
        count = s.count(old)
        if count == 0:
            return False  # anchor absent — this file doesn't match this patch set
        if count > 1:
            print(f"ERROR: anchor found {count} times in {path} — ambiguous, aborting", file=sys.stderr)
            sys.exit(1)
        s = s.replace(old, new)
        changed = True
        print(f"  applied [{marker.split('(')[0]}] in {os.path.basename(path)}")
    if changed:
        open(path, "w").write(s)
    return True


def main():
    # ── Try V6 layout first (≥ 2026.6.9) ──────────────────────────────────────
    # Providers are bundled in openclaw/dist/ with a content-addressed filename.
    v6_candidates = sorted(glob.glob(V6_GLOB))
    for path in v6_candidates:
        if try_apply(path, V6_PATCHES):
            print("pi-ai streaming patch applied (V6 layout: openclaw/dist/)")
            return

    # ── Fall back to V4 layout (≤ 2026.4.15) ──────────────────────────────────
    if try_apply(V4_PATH, V4_PATCHES):
        print("pi-ai streaming patch applied (V4 layout: pi-ai submodule)")
        return

    # ── Nothing matched ────────────────────────────────────────────────────────
    print(
        "ERROR: no matching openai-completions.js found.\n"
        "  V6 glob tried: " + V6_GLOB + "\n"
        "  V6 candidates: " + repr(v6_candidates) + "\n"
        "  V4 path tried: " + V4_PATH + "\n"
        "The pi-ai/provider layout may have changed in a new OpenClaw version.",
        file=sys.stderr,
    )
    sys.exit(1)


if __name__ == "__main__":
    main()
