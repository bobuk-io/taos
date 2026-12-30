-- The built-in Server Admin Mini App (app_id ?1) belongs to the admin account itself, so it needs
-- no bot and no subscription. Its owner, title, page and icon follow the broker's own copies, and
-- an unchanged row is not written again; created_at stays the first one.
INSERT INTO mini_apps (
    app_id, bot_account_id, title, html, created_at, icon_mime_type, icon_data, icon_sha256
) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
ON CONFLICT (app_id) DO UPDATE SET
    bot_account_id = excluded.bot_account_id,
    title = excluded.title,
    html = excluded.html,
    icon_mime_type = excluded.icon_mime_type,
    icon_data = excluded.icon_data,
    icon_sha256 = excluded.icon_sha256
WHERE mini_apps.bot_account_id IS NOT excluded.bot_account_id
   OR mini_apps.title IS NOT excluded.title
   OR mini_apps.html IS NOT excluded.html
   OR mini_apps.icon_sha256 IS NOT excluded.icon_sha256;
