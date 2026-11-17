import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

/// A message people can act on for a failed request to the BSAT server,
/// instead of the raw exception (e.g. a `FormatException` with the HTML of
/// the host's "under heavy load" page when the server is down).
String networkErrorMessage(Object error) {
  if (error is FormatException) {
    return 'The BSAT server is not responding right now. '
        'Please try again in a few minutes.';
  }
  if (error is TimeoutException) {
    return 'The BSAT server took too long to answer. Please try again.';
  }
  if (error is SocketException ||
      error is HandshakeException ||
      error is http.ClientException) {
    return 'No internet connection. Check your data or Wi-Fi and try again.';
  }
  return 'Network error: $error';
}
