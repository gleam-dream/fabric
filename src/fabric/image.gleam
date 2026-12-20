//// An image a tool returns beside its typed output, such as a screenshot.
//// The model sees it as an image inside the tool's result, not as text
//// (ADR 0048).

/// An image's media type, such as `image/png`, and its bytes in base64.
pub type Image {
  Image(mime_type: String, base64_data: String)
}
