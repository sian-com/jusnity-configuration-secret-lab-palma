// 申込画面の設定（ビルド時に public/assets/app.js へ埋め込まれる）
// ここに置いてよいのは、ブラウザに届いても困らない公開の値だけ。
// 連携先エンジンの接続先や秘密の値はサーバー側（services/web_api.py）だけが持つ。
export const LAB_CONFIG = {
  publicApiBase: "/api/public",
};
