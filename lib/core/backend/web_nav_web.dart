import 'package:web/web.dart' as web;

/// 整頁導去另一個網址（Google 登入）。
void webRedirect(String url) {
  web.window.location.href = url;
}

/// 用隱藏表單 POST 導頁（綠界付款頁規定要用表單 POST 帶參數進去）。
void webSubmitForm(String action, Map<String, String> params) {
  final web.HTMLFormElement form =
      web.document.createElement('form') as web.HTMLFormElement;
  form.method = 'POST';
  form.action = action;
  form.style.display = 'none';
  params.forEach((String name, String value) {
    final web.HTMLInputElement input =
        web.document.createElement('input') as web.HTMLInputElement;
    input.type = 'hidden';
    input.name = name;
    input.value = value;
    form.appendChild(input);
  });
  web.document.body!.appendChild(form);
  form.submit();
}

/// 拿掉網址上的 `?login=1`／`?paid=1` 等一次性參數，重新整理才不會重複觸發。
void webCleanUrl() {
  web.window.history.replaceState(null, '', web.window.location.pathname);
}
