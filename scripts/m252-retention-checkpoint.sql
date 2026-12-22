-- Read-only checkpoint for the Character M223 -> M252 cutover.
-- Compare under a proven write freeze, never instead of taking a backup.
-- Use the same session timezone/format across runs. Only aggregate hashes
-- leave the database. Do not commit outputs or export any row contents.
-- Deliberately project pre-existing columns, not M252 defaults, maintenance
-- state, presence, access versions or the six expected new assignments.
WITH preserved(area, item) AS (
  SELECT 'accounts', jsonb_build_array(id, deleted_at IS NOT NULL) FROM auth.users
  UNION ALL SELECT 'profiles', jsonb_build_array(id, user_id, status) FROM public.profiles
  UNION ALL SELECT 'roles', jsonb_build_array(id, user_id, role) FROM public.user_roles
  UNION ALL SELECT 'operators', jsonb_build_array(id, user_id, is_active) FROM public.operators
  UNION ALL SELECT 'characters', jsonb_build_array(id, name, fictional_age, is_active, is_visible, full_description)
    FROM public.characters
  UNION ALL SELECT 'conversations', jsonb_build_array(id, client_id, character_id, assigned_operator_id, status)
    FROM public.conversations
  UNION ALL SELECT 'handling', jsonb_build_array(id, conversation_id, work_item_id, operator_id, end_reason)
    FROM public.conversation_handling_cycles
  UNION ALL SELECT 'messages', jsonb_build_array(id, conversation_id, sender_type, sender_id, content,
    is_read, operator_id, handling_sequence, handling_cycle_id) FROM public.messages
  UNION ALL SELECT 'credit_wallets', jsonb_build_array(user_id, balance, lifetime_earned, lifetime_spent)
    FROM public.credit_wallets
  UNION ALL SELECT 'credit_moves', jsonb_build_array(id, user_id, amount, balance_after, type,
    message_id, package_id, message_attachment_id) FROM public.credit_transactions
  UNION ALL SELECT 'credit_requests', jsonb_build_array(id, client_id, credits_snapshot, status, transaction_id)
    FROM public.credit_requests
  UNION ALL SELECT 'point_wallets', jsonb_build_array(operator_id, balance, lifetime_earned, lifetime_adjusted)
    FROM public.operator_point_wallets
  UNION ALL SELECT 'point_moves', jsonb_build_array(id, operator_id, amount, balance_after, event_type,
    source_score_event_id, gift_reward_event_id, source_client_message_id) FROM public.operator_point_transactions
  UNION ALL SELECT 'stickers', jsonb_build_array(id, collection_id, price_credits, is_gift, is_active, object_path)
    FROM public.stickers
  UNION ALL SELECT 'sticker_messages', jsonb_build_array(id, message_id, sticker_id, price_credits_snapshot,
    charged_transaction_id, is_gift_purchase) FROM public.message_stickers
  UNION ALL SELECT 'paid_views', jsonb_build_array(id, attachment_id, conversation_id, client_id, gift_id,
    price_credits_snapshot, charged_transaction_id, gift_message_id, status) FROM public.gift_attachment_purchases
  UNION ALL SELECT 'gift_events', jsonb_build_array(id, purchase_id, status, reward_pool_points,
    eligible_operator_count, distributed_points, unallocated_points, sticker_send_attempt_id) FROM private.gift_reward_events
  UNION ALL SELECT 'gift_shares', jsonb_build_array(gift_reward_event_id, operator_id, amount, point_transaction_id)
    FROM private.gift_reward_allocations
  UNION ALL SELECT 'attachments', jsonb_build_array(id, message_id, media_asset_id, kind, access_mode,
    price_credits_snapshot, client_upload_id) FROM public.message_attachments
  UNION ALL SELECT 'uploads', jsonb_build_array(id, client_id, conversation_id, source_path,
    preview_path, status, message_id, message_attachment_id) FROM public.client_media_uploads
  UNION ALL SELECT 'character_media', jsonb_build_array(id, character_id, bucket_id, source_path,
    preview_path, status, sha256, byte_size, is_global) FROM public.character_media_assets
  UNION ALL SELECT 'storage_paths', jsonb_build_array(bucket_id, name, metadata->>'size', metadata->>'mimetype')
    FROM storage.objects
), row_hashes AS (
  SELECT area, encode(sha256(convert_to(item::text, 'UTF8')), 'hex') h
  FROM preserved
), areas(area) AS (
  VALUES ('accounts'), ('profiles'), ('roles'), ('operators'), ('characters'), ('conversations'),
         ('handling'), ('messages'), ('credit_wallets'), ('credit_moves'), ('credit_requests'),
         ('point_wallets'), ('point_moves'), ('stickers'), ('sticker_messages'), ('paid_views'),
         ('gift_events'), ('gift_shares'), ('attachments'), ('uploads'), ('character_media'), ('storage_paths')
)
SELECT a.area, count(h.h) AS rows_checked,
       encode(sha256(convert_to(coalesce(string_agg(h.h, '' ORDER BY h.h COLLATE "C"), ''), 'UTF8')), 'hex') AS fingerprint
FROM areas a LEFT JOIN row_hashes h USING (area)
GROUP BY a.area ORDER BY a.area COLLATE "C";
