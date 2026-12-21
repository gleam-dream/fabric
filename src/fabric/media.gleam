//// Media a tool returns beside its typed output, such as a screenshot or a
//// rendered PDF, which the model receives inside the tool's result
//// (`tool.bind_with_media`, ADR 0048).
////
//// A `Media` holds its media type, a file name for a document, and its
//// bytes, base64-encoded once when it is built. The constructors for PNG,
//// JPEG, WebP, GIF and PDF build what every built-in provider takes inside
//// a tool result. `image` and `file` build any other image or document
//// type; whether the model can read it depends on the provider, which may
//// refuse the request.
////
//// ```gleam
//// Ok(#(Clicked(x, y), [media.png(screenshot)]))
//// ```

import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// One image or document a tool returned.
pub opaque type Media {
  Media(mime_type: String, file_name: Option(String), base64: String)
}

/// Why `image` or `file` refused a media type.
pub type MediaError {
  /// The media type is not of the lowercase form `type/subtype`, each part
  /// a media type name: a letter or digit, then letters, digits and
  /// `!#$&-^_.+`.
  MalformedMimeType(mime_type: String)
  /// `image` was given a type outside `image/`.
  NotAnImage(mime_type: String)
  /// `file` was given an image type; build it with `image`.
  NotADocument(mime_type: String)
}

/// A PNG image.
pub fn png(bytes: BitArray) -> Media {
  image_of("image/png", bytes)
}

/// A JPEG image.
pub fn jpeg(bytes: BitArray) -> Media {
  image_of("image/jpeg", bytes)
}

/// A WebP image.
pub fn webp(bytes: BitArray) -> Media {
  image_of("image/webp", bytes)
}

/// A GIF image.
pub fn gif(bytes: BitArray) -> Media {
  image_of("image/gif", bytes)
}

/// A PDF document named `file_name`. An empty name is sent as
/// `document.pdf`.
pub fn pdf(file_name: String, bytes: BitArray) -> Media {
  document("application/pdf", file_name, "document.pdf", bytes)
}

/// An image of any other type, such as `image/avif`. A provider that does
/// not take the type refuses the request.
pub fn image(
  mime_type mime_type: String,
  bytes bytes: BitArray,
) -> Result(Media, MediaError) {
  case well_formed(mime_type), is_image_type(mime_type) {
    False, _ -> Error(MalformedMimeType(mime_type))
    True, False -> Error(NotAnImage(mime_type))
    True, True -> Ok(image_of(mime_type, bytes))
  }
}

/// A document of any other type, such as `text/csv`, sent to the provider
/// as a file named `file_name` (`document` when empty). A provider that
/// does not take the type in a tool result refuses the request: Anthropic
/// takes only PDF documents, and Gemini a short list of document types.
pub fn file(
  mime_type mime_type: String,
  file_name file_name: String,
  bytes bytes: BitArray,
) -> Result(Media, MediaError) {
  case well_formed(mime_type), is_image_type(mime_type) {
    False, _ -> Error(MalformedMimeType(mime_type))
    True, True -> Error(NotADocument(mime_type))
    True, False -> Ok(document(mime_type, file_name, "document", bytes))
  }
}

/// The media type, such as `image/png`.
pub fn mime_type(media: Media) -> String {
  media.mime_type
}

/// The file name of a document; none for an image.
pub fn file_name(media: Media) -> Option(String) {
  media.file_name
}

/// The bytes.
pub fn bytes(media: Media) -> BitArray {
  let assert Ok(bytes) = bit_array.base64_decode(media.base64)
  bytes
}

/// True for an image, false for a document.
pub fn is_image(media: Media) -> Bool {
  is_image_type(media.mime_type)
}

/// The bytes, base64-encoded with padding, as they are stored and sent.
/// For Fabric's adapter and codecs.
@internal
pub fn base64(media: Media) -> String {
  media.base64
}

/// Rebuilds media read from a record or a history, refusing what a
/// constructor could not have built. For Fabric's codecs only.
@internal
pub fn restore(
  mime_type: String,
  file_name: Option(String),
  base64: String,
) -> Result(Media, Nil) {
  case well_formed(mime_type), file_name, bit_array.base64_decode(base64) {
    False, _, _ | _, _, Error(_) -> Error(Nil)
    True, Some(name), _ ->
      case is_image_type(mime_type), string.trim(name) {
        False, "" | True, _ -> Error(Nil)
        False, _ -> Ok(Media(mime_type, file_name, base64))
      }
    True, None, _ ->
      case is_image_type(mime_type) {
        True -> Ok(Media(mime_type, None, base64))
        False -> Error(Nil)
      }
  }
}

/// An image has no file name, and a document always has one.
fn image_of(mime_type: String, bytes: BitArray) -> Media {
  Media(mime_type, None, encode(bytes))
}

fn document(
  mime_type: String,
  file_name: String,
  default: String,
  bytes: BitArray,
) -> Media {
  let file_name = case string.trim(file_name) {
    "" -> default
    _ -> file_name
  }
  Media(mime_type, Some(file_name), encode(bytes))
}

fn is_image_type(mime_type: String) -> Bool {
  string.starts_with(mime_type, "image/")
}

fn encode(bytes: BitArray) -> String {
  bit_array.base64_encode(bytes, True)
}

/// `type/subtype`, each a lowercase name as RFC 6838 restricts it: a letter
/// or digit, then at most 126 letters, digits and `!#$&-^_.+`.
fn well_formed(mime_type: String) -> Bool {
  case string.split(mime_type, "/") {
    [kind, subtype] -> name(kind) && name(subtype)
    _ -> False
  }
}

fn name(part: String) -> Bool {
  case string.to_graphemes(part) {
    [first, ..rest] ->
      alphanumeric(first)
      && list.length(rest) <= 126
      && list.all(rest, fn(c) {
        alphanumeric(c) || string.contains("!#$&-^_.+", c)
      })
    [] -> False
  }
}

fn alphanumeric(c: String) -> Bool {
  string.contains("abcdefghijklmnopqrstuvwxyz0123456789", c)
}
