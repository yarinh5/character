-- Same disposable session as priced-media-m122-fixture.sql, immediately before M251.
BEGIN;
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(1)::text, true);
SELECT set_config('cutover.text_id', public.send_client_message(pg_temp.cid(32),'cutover',pg_temp.cid(41))#>>'{message,id}', false);
SELECT set_config('cutover.pending', upload_id::text, false)
FROM public.create_client_media_upload_intent(pg_temp.cid(32),'image/webp');
SELECT set_config('cutover.processing', upload_id::text, false)
FROM public.create_client_media_upload_intent(pg_temp.cid(32),'image/webp');
SELECT set_config('cutover.done', upload_id::text, false)
FROM public.create_client_media_upload_intent(pg_temp.cid(32),'image/webp');
SET LOCAL ROLE service_role;
SET LOCAL "request.jwt.claim.role" = 'service_role';
SELECT set_config('cutover.claim', claim_token::text, false)
FROM public.claim_client_media_finalize_for_server(pg_temp.cid(1),current_setting('cutover.processing')::uuid);
SELECT set_config('cutover.photo_id', public.finalize_client_media_upload_for_server(
  pg_temp.cid(1),current_setting('cutover.done')::uuid,'old-image','image/webp',1024,claim_token
)#>>'{message,id}',false)
FROM public.claim_client_media_finalize_for_server(pg_temp.cid(1),current_setting('cutover.done')::uuid);
COMMIT;
