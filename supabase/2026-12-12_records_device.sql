-- records.device (mouse/touch) pre kognitívne testy; doplnené spätne z hb_runs; hb_submit ho ukladá
alter table public.records add column if not exists device text;
alter table public.records add constraint records_device_chk check (device is null or device in ('mouse','touch'));
-- (backfill a nová verzia hb_submit aplikované migráciou records_device)
