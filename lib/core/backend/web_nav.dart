// 瀏覽器導頁工具：網頁版用真的實作，其他平台是空殼（Android 不可 import package:web）。
export 'web_nav_stub.dart' if (dart.library.js_interop) 'web_nav_web.dart';
