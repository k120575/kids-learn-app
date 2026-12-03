/// 非網頁平台的空殼（見 web_nav.dart）。這些函式只會在 kIsWeb 時被呼叫。
void webRedirect(String url) {}

void webSubmitForm(String action, Map<String, String> params) {}

void webCleanUrl() {}
