/// Detects whether a custom-STT URL should use the ARM realtime upload path.
///
/// Compares hosts against the build-time `ARM_UPLOAD_URL` dart-define so this
/// fork never hard-codes the server address. When the define is empty, this
/// returns false and the upstream polling provider is kept.
///
/// [armUploadUrl] is a test override. Production callers omit it.
bool isArmRealtimeSttUrl(String? sttUrl, {String? armUploadUrl}) {
  const fromDefine = String.fromEnvironment('ARM_UPLOAD_URL');
  final armUpload = (armUploadUrl ?? fromDefine).trim();
  if (armUpload.isEmpty || sttUrl == null || sttUrl.trim().isEmpty) {
    return false;
  }
  final armHost = Uri.tryParse(armUpload)?.host;
  final sttHost = Uri.tryParse(sttUrl.trim())?.host;
  if (armHost == null || armHost.isEmpty || sttHost == null || sttHost.isEmpty) {
    return false;
  }
  return armHost.toLowerCase() == sttHost.toLowerCase();
}

/// Headers for an ARM realtime STT request.
///
/// A non-empty `ARM_UPLOAD_TOKEN` dart-define (or [token] in tests) replaces
/// any configured `Authorization` header, matching the offline uploader.
/// The token is not logged. When the define is empty, [configured] is returned
/// unchanged so a build without the define keeps the custom-STT headers.
Map<String, String> armRealtimeHeaders(Map<String, String> configured, {String? token}) {
  const fromDefine = String.fromEnvironment('ARM_UPLOAD_TOKEN');
  final resolved = (token ?? fromDefine).trim();
  final headers = Map<String, String>.from(configured);
  if (resolved.isEmpty) return headers;
  headers.removeWhere((key, _) => key.toLowerCase() == 'authorization');
  headers['Authorization'] = 'Bearer $resolved';
  return headers;
}
