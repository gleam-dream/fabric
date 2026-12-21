# Let a tool return media

<a id="adr-0048"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

A tool's result was its output codec's JSON, so the model saw only text. Some tools produce media the model should see as media:

- a computer-use tool acts, waits until the screen is still, and returns a screenshot;
- a report tool returns a PDF.

As base64 text, the model cannot see either. LLM Wire can carry content parts in a tool result ([LLM Wire ADR 0033](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0033-carry-content-parts-in-a-tool-result.md), not yet released).

## Decision

- **A tool returns media beside its typed output.** `tool.bind_with_media(definition, handler, classify)` takes a handler that answers `Result(#(output, List(Media)), error)`.
  - The output is encoded and shown exactly as for `bind` ([ADR 0038](0038-send-text-tool-output-as-text.md#adr-0038)), and the media travel beside it.
  - A text tool keeps `bind`, so the common case does not change.
  - Rejected: a reply builder (`tool.reply(output) |> tool.attach(media)`). It says what the tuple says, with one more type and two more functions.
  - Rejected: media inside the output codec. They would be encoded into the output's JSON and reach the model twice, once as text.
  - Rejected: an untyped content list as a tool's result. A tool author keeps the typed output codec.
- **`fabric/media` is Fabric's own value.** It is opaque and holds bytes base64-encoded once, when it is built.
  - `png`, `jpeg`, `webp` and `gif` build an image, and `pdf` builds a named document. These are the types every built-in provider takes inside a tool result.
  - `image(mime_type:, bytes:)` builds any other image type, and `file(mime_type:, file_name:, bytes:)` any other document type. Each checks that the type is well formed, two RFC 6838 media type names in lowercase, and of its kind. Whether the model can read the type depends on the provider.
  - The kind follows from the type: an image has no file name, since no provider sends one, and a document always has one, since OpenAI requires it. An empty name becomes `document.pdf` or `document`.
  - Its public reads are the type, the file name, the bytes and whether it is an image; the base64 form stays internal.
  - Fabric shares no type with LLM Wire beyond its adapter.
  - The record and history decoders rebuild media through the same checks, so a stored value cannot hold malformed base64.
- **The action keeps its media, and the transcript holds them.** `run.Succeeded` gains `media`, and so does `model.ToolResultMessage`.
  - A recovered run therefore sends the same result again.
  - `fabric.generated_messages` and `fabric.handover_history` carry the media to a follow-on run.
  - Both constructors gain a field instead of a new variant, so the compiler checks every match. A text result carries `[]`.
  - The break is migrated, not shimmed: Fabric's known consumers take the latest release.
- **The model adapter sends a result with media as LLM Wire's `ToolResultParts`.**
  - The result's text comes first, then each media item: an image as an inline image, a document as an inline file with its name.
  - The order is fixed, so a tool cannot interleave captions with its media.
  - A result without media stays `ToolResult`, so its request bytes are unchanged.
- **A provider that cannot take a media item refuses the next request, and the run ends with that model failure.**
  - Cases: a non-PDF document on Anthropic, a document in the result of Anthropic's computer-use toolset, an unsupported type on Gemini, and any media on a Gemini model before 3.
  - The refusal comes either from LLM Wire, during preparation and before any I/O, or from the provider as an HTTP 400 status. Neither is retried.
  - Fabric does not rewrite a refused item into text. The tool author chooses the media, and a tool that must run on several providers returns what all of them take: the named constructors.
  - Rejected: a text note in place of a part a provider refuses. Fabric would have to copy LLM Wire's per-provider rules, and the model would act on a result that silently lacks what the tool returned.
- **Record version 13 holds media.** A `succeeded` action state and a `tool_result` transcript message write a `media` list when they have media, and no key otherwise. Version 13 is the default writer. A record of an earlier version that holds media is refused.
- **An earlier writer refuses media before anything runs.**
  - A start of an agent that has a media tool, its own or a sub-agent's, is refused with `fabric.MediaUnsupported`. The same check refuses a graph's agent node, which then fails with `graph.OperationFailed`, since no child ran. A never-started record takes the child's id, as for a cancelled reservation, so the finished family can be pruned. A record already under the child's id leaves the node uncertain instead.
  - A start whose input holds media is refused with the same error.
  - Nothing has run yet, so no effect is stranded.
  - The check runs at start only. A run that holds media and is recovered or continued under a writer below 13 runs its tool, and then its commit is refused. A deployment therefore never moves its writer below 13 while runs with media can still be recovered.
  - Rejected: keeping the result without its media, as the status line does under an older writer ([ADR 0044](0044-record-the-status-line-as-sent.md#adr-0044)). For a screenshot tool the media are the result, and a model given the text alone acts blind, with nothing telling anyone.
- **History format `fabric.history.v4` holds media** as a `tool_result_with_media` message.
  - Each media item holds `mime_type`, `file_name` (null for an image) and `data`.
  - A list without media keeps the lowest format that holds it, so earlier releases still read it.
- **The view keeps media with their result.**
  - A result shown whole carries its media. An elided result drops them with its text, whether the model or the window elided it.
  - Its stub, its recall and its condensation stay text. A recall therefore brings back the result's text, never its media: once elided, a screenshot is not seen again.
  - Eliding a result to fit the window counts its media in what it saves, so the screenshots that fill a window are the ones elided.
  - An image counts a fixed 1,600 tokens toward the view's size. That is Anthropic's published rate for a screenshot of about one megapixel, so a larger image is undercounted.
  - A document counts as text of its decoded size. That overstates most PDFs, so the view errs toward eliding.
- **Media count toward the result bound.**
  - `agent.with_max_result_bytes` (1 MiB by default) bounds a result's text and its media's base64 bytes together.
  - A result over the bound stops the run, as before.
  - A full-screen PNG can exceed the bound, so a screenshot tool shrinks the image first.
- **Erasure does not reach media.**
  - A break-glass erasure ([ADR 0047](0047-erase-a-text-from-a-finished-family-as-a-break-glass-act.md#adr-0047)) rewrites a result's text and keeps its media. Text inside an image or a PDF is not found.
  - Removing media today means deleting the runs that hold them.
  - Erasing media is left for its own decision.
- **A custom model handles media or fails.** A `fabric/model.Model` an application writes receives media in `ToolResultMessage`. One that cannot send them fails the turn, for example with `ModelError(InvalidRequest(..))`, and does not drop them. Fabric cannot check this; only a test double may ignore them.
- **Policy and approval see the call, not its result**, so they are unchanged.
- **Reads, settling tools and reconciliations carry no media.**
  - A read's recalled result would replay stale media. A tool that looks at the screen is therefore bound with `bind_with_media`, not `read`.
  - `bind_settling` and a reconciliation settle a typed output alone.
  - Graph operations return typed values, not tool results.

## Evidence and limits

- The provider forms are LLM Wire's. They follow each provider's documentation; there is no live recording.
- `test/fabric/tool_media_test.gleam` runs tools bound with media through a run. It covers:
  - images reaching the model, and a PDF reaching OpenAI as an `input_file`;
  - media staying in the action and the transcript;
  - the history codec, its refusal of earlier formats, and its refusal of malformed media;
  - the older writer's refusals at start, both for a media tool and for input that holds media, with `MediaUnsupported`;
  - the result bound;
  - the view's size for an image and for a document;
  - the media constructors.
- `test/fabric/record_test.gleam` round-trips an image and a document in version 13. It also refuses media in earlier versions and when they are malformed.
- `test/fabric/view_test.gleam` fills a window with screenshot results and checks that the newest is elided with its media.
- `examples/usage/src/usage/screen.gleam` is the computer-use flow: act, wait until the screen is still, screenshot, then return the PNG beside a typed output, in an agent with a view. Its `fabric/llm` configuration is shown in its documentation, not compiled: the usage project does not depend on LLM Wire.
  - When the screenshot fails after the click, the failure goes in the output, not in an error, so the model does not act twice.
- LLM Wire 0.7.0 publishes `ToolResultParts`, and Fabric requires `llm_wire >= 0.7.0 and < 0.8.0`.

## Consequences

- Breaking change:
  - `run.Succeeded(content)` becomes `run.Succeeded(content, media)`.
  - `model.ToolResultMessage(call_id, content)` becomes `model.ToolResultMessage(call_id, content, media)`.
  - A constructor gains `[]`; a pattern gains `_` or `..`.
- A version 12 reader refuses every version 13 record. A rolling deployment therefore keeps writer 12 until every node reads 13, and media tools wait until then.
- Each request carries every media item still in the conversation, and LLM Wire refuses a request over its byte bound, 1 MiB by default, which ends the run.
  - A view ([ADR 0033](0033-let-the-model-manage-its-view.md#adr-0033)) bounds media by tokens, not bytes: a 200,000-token window holds about 120 screenshots, far beyond any request bound.
  - An application sizes the two together: a window that holds N screenshots, and a request bound that holds N of its largest PNGs.
  - A view bound on media themselves, such as keeping media only on the newest results, is left for its own decision.
- A record holds each media item twice: once in its action and once in its transcript message.
  - A backend that stores a run as one value rewrites them on every commit.
  - A long computer-use run therefore grows its record, and its write volume, with every screenshot it keeps.
  - Storing each item once is left for its own decision.
