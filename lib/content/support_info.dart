/// 對外公開的客服信箱（Kevin 2026-12-17 指定）。後端同值：server/src/refund.ts 的 CONTACT_EMAIL。
const String kContactEmail = 'k120575@gmail.com';

/// 網頁版購買的退款與收款說明（付費頁顯示）。
/// 天數與次數的判斷在後端 server/src/refund.ts，改規則時兩邊要一起改。
const String kWebPurchaseTerms =
    'NT\$350 為新台幣含稅價，付款後 7 天內可退款（每個帳號可自助申請一次）。\n'
    '退款方式：到「設定」的帳號區按「申請退款」，款項退回原信用卡。\n'
    '付款服務由綠界科技 ECPay 提供。問題與退款聯絡：$kContactEmail';
