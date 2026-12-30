-- A previous admin's instance of the Server Admin app.
DELETE FROM mini_app_instances WHERE app_id = ?1 AND recipient_account_id <> ?2;
