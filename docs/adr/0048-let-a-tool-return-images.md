# Let a tool return images

<a id="adr-0048"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

A tool's result was its output codec's JSON, so the model saw only text. A computer-use agent built on a VNC client (screenshot, click, type) needs the model to see a screenshot as an image; sent as base64 text it is unreadable. LLM Wire now carries content parts in a tool result (its ADR 0033, `message.ToolResultParts`), in each provider's own tool-result form.

## Decision

- **A tool returns images beside its typed output.** `tool.bind_with_images(definition, handler, classify)` takes a handler that answers `Result(#(output, List(image.Image)), error)`. `image.Image(mime_type:, base64_data:)` is Fabric's own value; Fabric shares no type with LLM Wire beyond its adapter. The output is encoded and shown exactly as for `bind` (ADR 0038); the images travel beside it.
  - Rejected: images inside the output codec. They would be encoded into the output's JSON and reach the model twice, once as text.
  - Rejected: a separate `Image` failure or result kind. A screenshot is part of a successful result, not another outcome.
  - Not added yet: images from `read`, `bind_settling` and graph operations. Each needs its own decision about recall, late settlement and graph outputs; no consumer asks for them.
- **The action keeps its images, and the transcript holds them.** `run.Succeeded` gains `images`, and `model.ToolResultMessage` gains `images`, so a recovered run sends the same result again, and `fabric.generated_messages` and `fabric.handover_history` carry them to a follow-on run. Both constructors gain a field instead of a new variant, so every match in Fabric and its consumers is checked by the compiler; text results carry `[]`. Consumers always take the latest release, so the break is migrated, not shimmed.
- **The model adapter sends a result with images as LLM Wire's `ToolResultParts`**: the result's text, then each image as an inline image part. A result without images stays `ToolResult`, so its request bytes are unchanged.
- **Record version 13 holds images.** A `succeeded` action state and a `tool_result` transcript message write an `images` list when they have images, and no key otherwise. Version 13 is the default writer. A reader refuses a record of an earlier version that holds images.
  - **With a writer below 13 a tool's images are left out** of the action and the transcript, and the model receives the output alone. Refusing would stop a run after the tool's effect; the status line (ADR 0044) already sets this precedent for a model-visible extra an older writer cannot hold. Original input that holds images, such as a follow-on run's history, is refused with `HistoryUnsupported` before anything is stored, as for view history under a writer below 11: nothing has run yet. The encoder's own refusal of a state with images under an older writer is a guard the runner never reaches.
- **History format `fabric.history.v4` holds images** as a `tool_result_with_images` message. A list without images keeps the lowest format that holds it, so it stays readable by earlier releases.
- **The view keeps an image with its result.** A result shown whole carries its images; an elided result, the model's or the window's, drops them with its text, and its stub, recall and condensation stay text. Each image counts a fixed estimate of 1,600 tokens toward the view's size, about one megapixel on the providers that publish a rate; the view does not decode an image to read its size.
- **Images count toward the result bound.** `agent.with_max_result_bytes` (1 MiB by default) bounds a result's text and its images' base64 bytes together; a result over it stops the run, as before.
- **Erasure works on text.** A break-glass erasure (ADR 0047) rewrites a result's text and keeps its images.

## Evidence and limits

- The provider forms are LLM Wire's (its ADR 0033); they are documentation-shaped there, with no live recording.
- `test/fabric/record_test.gleam` round-trips images in version 13 and refuses them in earlier versions. `test/fabric/tool_images_test.gleam` runs a tool bound with images through a run: the images reach the model request, stay in the action and transcript, survive the record and history codecs, are dropped under a version 12 writer, refuse image-bearing input under it, and count toward the result bound and the view's size. That an elided result drops its images is held by the view's code, with no test of its own.
- This change depends on an unreleased LLM Wire. Until LLM Wire publishes `ToolResultParts`, `gleam.toml` pins it by git commit, which blocks a Hex release of Fabric.

## Consequences

- Breaking change: `run.Succeeded(content)` is `run.Succeeded(content, images)` and `model.ToolResultMessage(call_id, content)` is `model.ToolResultMessage(call_id, content, images)`. A constructor gains `[]`; a pattern gains `_` or `..`.
- A version 12 reader refuses every version 13 record, so a rolling deployment keeps writer 12 until every node reads 13.
- Each request carries every image still in the conversation. An agent that takes many screenshots keeps its requests small with a view (ADR 0033 of this repository) that elides old results.
