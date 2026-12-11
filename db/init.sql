-- 教材用の架空データベース（実在のサービス・事業者とは無関係）
-- lab_web     : 申込画面の API（web_api.py）が使う接続ロール
-- lab_partner : 見積・申込を受け持つ連携先エンジン（partner_api.py）が使う接続ロール
-- 下の DB パスワードは演習の範囲外として固定のデモ値のままにしている（本ラボで扱うのは連携先の秘密の値だけ）

CREATE ROLE lab_web LOGIN PASSWORD 'lab_web_demo_pass';
CREATE ROLE lab_partner LOGIN PASSWORD 'lab_partner_demo_pass';

-- 申込画面で一般に公開している物件・料金の情報
CREATE TABLE storage_units (
    unit_code    TEXT PRIMARY KEY,
    site_name    TEXT NOT NULL,
    size_label   TEXT NOT NULL,
    monthly_fee  INTEGER NOT NULL,
    is_published BOOLEAN NOT NULL DEFAULT TRUE
);

-- 連携先エンジンだけが扱う申込情報（架空の個人情報）
CREATE TABLE partner_applications (
    application_id INTEGER PRIMARY KEY,
    unit_code      TEXT NOT NULL REFERENCES storage_units(unit_code),
    applicant_name TEXT NOT NULL,
    phone          TEXT NOT NULL,
    email          TEXT NOT NULL,
    address        TEXT NOT NULL,
    status         TEXT NOT NULL,
    internal_note  TEXT NOT NULL
);

-- 連携先エンジンへのアクセス記録（秘密の値そのものは残さず、指紋だけを記録する）
CREATE TABLE partner_access_logs (
    log_id        BIGSERIAL PRIMARY KEY,
    logged_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    endpoint      TEXT NOT NULL,
    decision      TEXT NOT NULL,
    credential_fp TEXT,
    client_addr   TEXT
);

INSERT INTO storage_units (unit_code, site_name, size_label, monthly_fee, is_published) VALUES
    ('U-101', 'サンプル区第1ストレージ', '0.8畳', 5800, TRUE),
    ('U-102', 'サンプル区第1ストレージ', '1.5畳', 8800, TRUE),
    ('U-103', 'サンプル区第2ストレージ', '3畳', 14800, TRUE),
    ('U-104', 'サンプル区第2ストレージ', '2畳（募集停止中）', 9900, FALSE);

INSERT INTO partner_applications VALUES
    (501, 'U-101', '山田 太郎', '090-0000-0011', 'taro.yamada@example.invalid', '東京都サンプル区1-2-3', 'contracted', '社内メモ：鍵の受け渡し済み'),
    (502, 'U-102', '佐藤 花子', '090-0000-0022', 'hanako.sato@example.invalid', '東京都サンプル区4-5-6', 'reviewing', '社内メモ：本人確認書類の再提出待ち'),
    (503, 'U-103', '鈴木 一郎', '090-0000-0033', 'ichiro.suzuki@example.invalid', '東京都サンプル区7-8-9', 'cancelled', '社内メモ：解約手続き完了');

-- 最小権限：ロールごとに必要な表・操作だけを許可する
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC;

-- 申込画面の API は公開の物件・料金だけを読める（申込者・アクセス記録には触れない）
GRANT SELECT (unit_code, site_name, size_label, monthly_fee, is_published) ON storage_units TO lab_web;

-- 連携先エンジンは見積・申込の参照と、アクセス記録の追記だけができる（記録の書き換え・削除・参照は不可）
GRANT SELECT ON storage_units TO lab_partner;
GRANT SELECT (application_id, unit_code, applicant_name, phone, email, address, status) ON partner_applications TO lab_partner;
GRANT INSERT (endpoint, decision, credential_fp, client_addr) ON partner_access_logs TO lab_partner;
GRANT USAGE ON SEQUENCE partner_access_logs_log_id_seq TO lab_partner;
