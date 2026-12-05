# Prompt templates for peer-ai

Fill the `<...>` parts, save to a file, pass with `ask.sh <peer> -f FILE`. Keep the output
contract: it makes the answers comparable across peers and easy to verify.

## Shared output contract (append to every template)

```
## Output format
Return Markdown only. For each finding:
- **[SEVERITY] title** (SEVERITY = critical | high | medium | low)
  - Location: path/to/file.ext:LINE
  - Evidence: the exact code or behaviour that shows the problem (quote it)
  - Why it matters: one or two sentences
  - Suggested fix: short, concrete
  - Confidence: high | medium | low
If you find nothing worth reporting, answer exactly: NO ISSUES.
Do not restate the code. Do not pad. Do not modify any files.
```

## 1. Code review (second opinion)

Pass the change with `--diff uncommitted` / `--diff base:main`, or use `--native-review`.

```
You are reviewing a change in <project: one line on what it is, language, framework>.

## Intent of the change
<what the author meant to do, taken from the task or commit message; NOT your own findings>

## Scope
Review only the diff below and the code it touches. You may open other files in the
repository to check callers and invariants. Out of scope: <style nits / generated files / ...>.

## Focus
1. Correctness and edge cases (null/empty, off-by-one, concurrency, error paths)
2. Security (injection, authz, secrets, unsafe deserialisation)
3. Behaviour changes for existing callers / backwards compatibility
4. Missing or wrong tests

<shared output contract>
```

Tip: run one extra pass **without** the "Intent" section. Intent notes can hide hardening gaps.

## 2. Debugging: fresh hypotheses

```
A bug in <project>. I need ranked hypotheses for the root cause, not a fix yet.

## Symptom
<exact error / wrong output, with the command that reproduces it>

## Expected
<what should happen>

## Relevant code
<paths to read; the peer can open them>

## Already ruled out (with the evidence)
- <hypothesis> — ruled out because <observation>

## Answer format
Up to 5 hypotheses, most likely first. For each: the mechanism, the file:line where it would
happen, and one cheap experiment that would confirm or refute it.
```

Do not include your current favourite hypothesis unless it is in "ruled out".

## 3. Large-context sweep (Gemini)

Let Gemini read the tree itself; do not paste it.

```
Repository root is the current directory. Read whatever you need.

Question: <e.g. "Is input validation applied on every HTTP handler that writes to the DB?">

Method: list every <handler/call site/config> you found with file:line, then answer the
question for each one (yes / no / unclear + one-line reason). Finish with a summary count.
Be exhaustive rather than brief; say explicitly which directories you did not inspect.
```

## 4. Design / architecture critique

```
We need to decide <decision> for <project>.

## Constraints
<scale, latency, team size, existing stack, deadlines>

## Options under consideration
A. <option> — <one line>
B. <option> — <one line>

Evaluate each option against the constraints. Name the failure mode most likely to hurt us
for each. Recommend one, say what would change your mind, and list anything we have not considered.
Keep it under 400 words.
```

For a council, send the same file to both peers and compare where they disagree.

## 5. Verification of a finished fix

```
I changed <files> to fix <bug>. The diff is below.
1. Does the change fix the root cause, or only the symptom? Explain.
2. What input would still break it?
3. Which existing behaviour could regress?
Answer each point briefly, with file:line references.
```

## 6. Pushing back (follow-up in the same session)

```
ask.sh codex --resume <session-id> -- "Your finding about <x> at <file:line>: the code there is
<quote>, and <test/evidence> shows <result>. Do you still hold it? If yes, show the exact
execution path; if not, withdraw it."
```
