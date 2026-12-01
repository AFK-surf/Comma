package surf.comma.android.chat.share

/**
 * The store pages' QR codes the share card carries: version 7 (45 × 45) at error-correction level H, one bit a
 * module, row by row. Both are one version so their dots are the same size side by side. They are what the desktop
 * card encodes for the same addresses (`shareQrCode.ts`), and the iOS card carries the same two.
 */
internal object ShareCardCodes {
    const val SIZE = 45
    const val IOS_STORE = "https://apps.apple.com/app/id6817786267"
    const val ANDROID_STORE = "https://play.google.com/store/apps/details?id=surf.comma.android"
    const val IOS = "/mgdU4v8Exkq7JBurXn0xLt1KYO+tdunsP+nrsE1PHDBB/qqqqqv4AexHF4AGzEflxhlgNDJHV7EtJmCu9LAQQAAcSW2sa7B5+ZtzpKpSKhrP0to3hq72US90lTTO/MIJ9TpPGdJ+DD6lSuiXyaY7eX6N/6E/Mxi/GZsY+t5qttqfRlXEOcWH5Yv67/B6JkldPpl2j/yTWUgwSXtkbq+H7oTLvhtTYp+82ig4Pl+nCmA7Lxmx7BMARvr64xZC4uCv4hA+37y9g4J0kmtZPlY+YBoTE1EW/rBKiNq0E5xHaUeuqS/lY+N1b/FaY6uigt27m8E7CNj/v/mRVttuAA="
    const val ANDROID = "/j40J0v8E1VwFpBukr3X5Lt02dMaNdurG/gXrsEAZHdBB/qqqqqv4Bm/Hw4AM6OvzF6FxInbNmFN/W7MrG9r8j0rqoGhVKuXEAL39wJj801tkkgKBxs2yxm82uR94Jw7LAT44w7+zuCEbpQT1Z9wyQP4AfmG+uR1pFkMZKtf61Xq9RbnHDkav+J/k2/EyDYjAisxt1V6xFGQpXdjZdL81ATfX2a7NsE9/hxyEGT1TZkdaQEhRjea2Ewjiypz/GPCoKKkytbwrqJ7fpmtN/4S/ABK1FWEU/r9q9or0EghExkeunvPmf/l1v29u2iusum2j4UEuLi+pB/mFfKDsgA="
}
