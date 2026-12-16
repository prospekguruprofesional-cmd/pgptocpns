-- =====================================================================
-- PGPtocpns · Skema database Supabase
-- Tryout online SKD CPNS (TWK, TIU, TKP) dengan event gratis,
-- pembelian paket, verifikasi admin, dan peringkat.
--
-- Cara pakai:
--   1. Buka Supabase → SQL Editor → New query.
--   2. Tempel seluruh isi file ini, lalu klik Run.
--   3. Aman dijalankan berulang kali: tabel yang sudah ada tidak diubah,
--      aturan akses (policy) dibuat ulang dengan isi yang sama.
--   4. Setelah mendaftar di situs, jadikan akunmu admin dengan perintah
--      di bagian paling bawah file ini.
-- =====================================================================


-- ---------------------------------------------------------------------
-- 1. Tabel
-- ---------------------------------------------------------------------

-- Biodata peserta. Baris dibuat otomatis oleh trigger saat_daftar.
create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  username    text not null check (char_length(username) >= 3),
  email       text,
  jk          text check (jk in ('Laki-laki', 'Perempuan')),
  angkatan    text,
  jurusan     text,
  created_at  timestamptz not null default now()
);

-- Daftar akun admin. Tidak bisa dibaca langsung dari situs; cek lewat is_admin().
create table if not exists public.admins (
  user_id  uuid primary key references auth.users(id) on delete cascade
);

-- Akses paket premium per peserta ('Paket 1' sampai 'Paket 5', atau 'semua').
create table if not exists public.akses (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references auth.users(id) on delete cascade,
  paket       text not null,
  sumber      text default 'manual',
  created_at  timestamptz not null default now(),
  unique (user_id, paket)
);

-- Event tryout gratis mingguan.
create table if not exists public.events (
  id          bigint generated always as identity primary key,
  nama        text not null,
  paket       text not null,
  buka        timestamptz not null,
  tutup       timestamptz not null,
  link        text,
  created_at  timestamptz not null default now(),
  check (tutup > buka)
);

-- Peserta event gratis beserta bukti follow/repost dan skornya.
create table if not exists public.event_entries (
  event_id    bigint not null references public.events(id) on delete cascade,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  platform    text check (platform in ('Instagram', 'TikTok')),
  akun        text,
  bukti       text,                     -- path file di bucket 'bukti'
  mulai       bigint,                   -- waktu mulai (ms)
  skor        jsonb,
  done        boolean not null default false,
  status      text not null default 'ok' check (status in ('ok', 'cabut')),
  created_at  timestamptz not null default now(),
  primary key (event_id, user_id)
);

-- Skor terbaik tiap peserta per paket (dipakai halaman Peringkat).
create table if not exists public.hasil (
  user_id  uuid not null references public.profiles(id) on delete cascade,
  paket    integer not null check (paket between 1 and 5),
  nama     text,
  jawaban  jsonb,
  w        integer,
  i        integer,
  k        integer,
  tot      integer not null,
  ok       boolean not null default false,
  t        timestamptz not null default now(),
  primary key (user_id, paket)
);

-- Pesanan pembelian paket (bayar → kirim bukti → diverifikasi admin).
create table if not exists public.orders (
  id          bigint generated always as identity primary key,
  kode        text not null unique,
  user_id     uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  paket       text[] not null,
  total       integer not null check (total >= 0),
  metode      text,
  bukti       text,                     -- path file di bucket 'bukti'
  catatan     text,                     -- nama pengirim
  status      text not null default 'menunggu' check (status in ('menunggu', 'lunas', 'ditolak')),
  created_at  timestamptz not null default now()
);

-- Pengaturan situs (penguncian premium, harga, paket tampil, info pembayaran, QRIS).
create table if not exists public.setelan (
  key    text primary key,
  value  jsonb not null
);


-- ---------------------------------------------------------------------
-- 2. Fungsi dan trigger
-- ---------------------------------------------------------------------

-- Apakah pengguna yang sedang masuk adalah admin?
create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $$
  select exists (select 1 from public.admins where user_id = auth.uid());
$$;
revoke execute on function public.is_admin() from public, anon;
grant execute on function public.is_admin() to authenticated;

-- Membuat baris profil dari data pendaftaran.
create or replace function public.buat_profil()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  insert into public.profiles (id, username, email, jk, angkatan, jurusan)
  values (new.id, coalesce(new.raw_user_meta_data->>'username', split_part(new.email, '@', 1)), new.email,
    new.raw_user_meta_data->>'jk', new.raw_user_meta_data->>'angkatan', new.raw_user_meta_data->>'jurusan')
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists saat_daftar on auth.users;
create trigger saat_daftar
  after insert on auth.users
  for each row execute function public.buat_profil();

-- Peserta tidak bisa mengubah status, waktu mulai, atau skor event yang sudah selesai.
create or replace function public.jaga_entri()
returns trigger
language plpgsql
set search_path to 'public'
as $$
begin
  if not public.is_admin() then
    new.status := old.status;
    if old.mulai is not null then new.mulai := old.mulai; end if;
    if old.done then new.done := true; new.skor := old.skor; end if;
  end if;
  return new;
end $$;

drop trigger if exists jaga_entri on public.event_entries;
create trigger jaga_entri
  before update on public.event_entries
  for each row execute function public.jaga_entri();


-- ---------------------------------------------------------------------
-- 3. Aturan akses (Row Level Security)
-- ---------------------------------------------------------------------

alter table public.profiles       enable row level security;
alter table public.admins         enable row level security;
alter table public.akses          enable row level security;
alter table public.events         enable row level security;
alter table public.event_entries  enable row level security;
alter table public.hasil          enable row level security;
alter table public.orders         enable row level security;
alter table public.setelan        enable row level security;

-- profiles
drop policy if exists "baca profil sendiri" on public.profiles;
create policy "baca profil sendiri" on public.profiles
  for select using (auth.uid() = id);
drop policy if exists "admin baca semua profil" on public.profiles;
create policy "admin baca semua profil" on public.profiles
  for select using (is_admin());
drop policy if exists "ubah profil sendiri" on public.profiles;
create policy "ubah profil sendiri" on public.profiles
  for update using (auth.uid() = id) with check (auth.uid() = id);

-- admins: sengaja tanpa policy (hanya dibaca oleh is_admin()).

-- akses
drop policy if exists "baca akses sendiri" on public.akses;
create policy "baca akses sendiri" on public.akses
  for select using (auth.uid() = user_id);
drop policy if exists "admin baca semua akses" on public.akses;
create policy "admin baca semua akses" on public.akses
  for select using (is_admin());
drop policy if exists "admin beri akses" on public.akses;
create policy "admin beri akses" on public.akses
  for insert with check (is_admin());
drop policy if exists "admin cabut akses" on public.akses;
create policy "admin cabut akses" on public.akses
  for delete using (is_admin());

-- events
drop policy if exists "semua bisa melihat event" on public.events;
create policy "semua bisa melihat event" on public.events
  for select using (true);
drop policy if exists "admin kelola event" on public.events;
create policy "admin kelola event" on public.events
  for all using (is_admin()) with check (is_admin());

-- event_entries
drop policy if exists "peserta baca entri sendiri" on public.event_entries;
create policy "peserta baca entri sendiri" on public.event_entries
  for select using (auth.uid() = user_id or is_admin());
drop policy if exists "peserta ikut event" on public.event_entries;
create policy "peserta ikut event" on public.event_entries
  for insert with check (
    auth.uid() = user_id and status = 'ok'
    and exists (select 1 from public.events e
                where e.id = event_entries.event_id and now() between e.buka and e.tutup)
  );
drop policy if exists "peserta perbarui entri sendiri" on public.event_entries;
create policy "peserta perbarui entri sendiri" on public.event_entries
  for update using (auth.uid() = user_id or is_admin())
  with check (auth.uid() = user_id or is_admin());

-- hasil (peringkat)
drop policy if exists "peserta lihat peringkat" on public.hasil;
create policy "peserta lihat peringkat" on public.hasil
  for select using (auth.role() = 'authenticated');
drop policy if exists "peserta simpan nilai" on public.hasil;
create policy "peserta simpan nilai" on public.hasil
  for insert with check (
    auth.uid() = user_id and (
      -- penguncian premium tidak aktif
      coalesce((select s.value = 'true'::jsonb from public.setelan s where s.key = 'gate'), false) = false
      -- atau memiliki paket tersebut
      or exists (select 1 from public.akses a
                 where a.user_id = auth.uid() and (a.paket = 'semua' or a.paket = 'Paket ' || hasil.paket::text))
      -- atau mengikuti event gratis yang memakai paket tersebut
      or exists (select 1 from public.event_entries ee join public.events e on e.id = ee.event_id
                 where ee.user_id = auth.uid() and ee.status = 'ok' and e.paket = 'Paket ' || hasil.paket::text)
    )
  );
drop policy if exists "peserta perbarui nilai" on public.hasil;
create policy "peserta perbarui nilai" on public.hasil
  for update using (auth.uid() = user_id) with check (auth.uid() = user_id);

-- orders (pesanan)
drop policy if exists "pembeli buat pesanan" on public.orders;
create policy "pembeli buat pesanan" on public.orders
  for insert with check (auth.uid() = user_id and status = 'menunggu');
drop policy if exists "pembeli lihat pesanan sendiri" on public.orders;
create policy "pembeli lihat pesanan sendiri" on public.orders
  for select using (auth.uid() = user_id or is_admin());
drop policy if exists "admin ubah pesanan" on public.orders;
create policy "admin ubah pesanan" on public.orders
  for update using (is_admin()) with check (is_admin());

-- setelan
drop policy if exists "semua bisa membaca setelan" on public.setelan;
create policy "semua bisa membaca setelan" on public.setelan
  for select using (true);
drop policy if exists "admin ubah setelan" on public.setelan;
create policy "admin ubah setelan" on public.setelan
  for all using (is_admin()) with check (is_admin());


-- ---------------------------------------------------------------------
-- 4. Penyimpanan bukti (screenshot follow/repost dan bukti pembayaran)
--    Berkas disimpan di folder bernama ID pengguna: <user_id>/nama-file.jpg
-- ---------------------------------------------------------------------

insert into storage.buckets (id, name, public)
values ('bukti', 'bukti', false)
on conflict (id) do nothing;

drop policy if exists "unggah bukti sendiri" on storage.objects;
create policy "unggah bukti sendiri" on storage.objects
  for insert with check (bucket_id = 'bukti' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "ganti bukti sendiri" on storage.objects;
create policy "ganti bukti sendiri" on storage.objects
  for update using (bucket_id = 'bukti' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "lihat bukti" on storage.objects;
create policy "lihat bukti" on storage.objects
  for select using (bucket_id = 'bukti' and ((storage.foldername(name))[1] = auth.uid()::text or is_admin()));


-- ---------------------------------------------------------------------
-- 5. Pengaturan awal (tidak menimpa pengaturan yang sudah ada)
--    Info rekening, e-wallet, dan QRIS diisi dari Panel admin di situs.
-- ---------------------------------------------------------------------

insert into public.setelan (key, value) values
  ('gate',  'false'::jsonb),   -- penguncian premium (true = paket hanya untuk pemilik akses)
  ('harga', '30000'::jsonb),   -- harga per paket (Rp)
  ('off',   '[]'::jsonb)       -- paket yang disembunyikan, contoh: ["Paket 5"]
on conflict (key) do nothing;


-- ---------------------------------------------------------------------
-- 6. Dua akun admin
--    a. Kedua admin mendaftar dulu di situs (email dan kata sandi).
--    b. Ganti 'admin1@contoh.com' dan 'admin2@contoh.com' di bawah
--       dengan email mereka (di kedua perintah), lalu jalankan.
--    Perintah pertama mengonfirmasi email mereka secara manual, berguna
--    jika tautan konfirmasi di email tidak bisa dibuka atau kedaluwarsa.
--    Perintah kedua menjadikan keduanya admin.
--    Selama email masih contoh, kedua perintah tidak mengubah apa pun.
-- ---------------------------------------------------------------------

update auth.users
set email_confirmed_at = now()
where lower(email) in (lower('royhan.nb@gmail.com'), lower('muhammadrofiqi372@gmail.com'))
  and email_confirmed_at is null;

insert into public.admins (user_id)
select id from auth.users
where lower(email) in (lower('royhan.nb@gmail.com'), lower('muhammadrofiqi372@gmail.com'))
on conflict do nothing;

-- Cek hasilnya: daftar admin yang aktif.
select u.email, u.email_confirmed_at is not null as terkonfirmasi
from public.admins a join auth.users u on u.id = a.user_id;
