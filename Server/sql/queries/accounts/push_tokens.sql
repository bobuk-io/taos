SELECT token.account_id, token.device_id, token.platform, token.environment, token.token,
       token.bundle_id, token.updated_at, token.push_tag, token.accepts
FROM device_push_tokens AS token
JOIN devices AS device
  ON device.account_id = token.account_id AND device.device_id = token.device_id
WHERE token.account_id = ?1 AND device.active = 1
  -- docs/protocol.md "Frozen accounts": a frozen account's tokens are not used.
  AND NOT EXISTS (SELECT 1 FROM accounts
                  WHERE accounts.account_id = token.account_id AND accounts.frozen_at IS NOT NULL)
ORDER BY token.device_id;
