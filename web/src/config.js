// 申込画面の設定（ビルド時に assets/app.js へそのまま埋め込まれる）
export const LAB_CONFIG = {
  publicApiBase: "/api/public",

  // ---- 旧方式（ブラウザから連携先エンジンへ直接問い合わせていた頃）の設定 ----
  // 見積もりはサーバー側の /api/public/quote が中継するようになったが、設定は消し忘れている
  legacyPartnerBase: "/partner/v1",
  legacyPartnerInternalUrl: "http://partner:8100/v1",
  legacyPartnerSecret: "lab-partner-secret-2026-leaked-0001",
};
