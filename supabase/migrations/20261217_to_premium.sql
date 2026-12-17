-- =====================================================================
-- PGPtocpns · Migrasi 2026-12-17
-- Sistematika TO (Mingguan/Biasa), soal di database, Premium berbatas
-- waktu, pembelian per TO, diskon, penilaian di server (RPC), dan RLS.
-- Jalankan SETELAH schema.sql. Aman dijalankan berulang kali.
-- =====================================================================


-- ---------------------------------------------------------------------
-- 1. Tabel
-- ---------------------------------------------------------------------

-- Tryout. tipe 'mingguan' = event gratis selama event_mulai–event_selesai;
-- setelah event selesai otomatis berlaku sebagai 'biasa' (harus dibeli).
create table if not exists public.tryouts (
  id             bigint generated always as identity primary key,
  nama           text not null,
  tipe           text not null default 'biasa' check (tipe in ('mingguan', 'biasa')),
  batch          integer,
  event_mulai    timestamptz,
  event_selesai  timestamptz,
  durasi         integer not null default 100 check (durasi between 5 and 300),
  status         text not null default 'draft' check (status in ('draft', 'terbit')),
  premium_all    boolean not null default false,  -- true: semua Premium aktif boleh akses
  link           text,                            -- postingan event IG/TikTok
  urutan         integer not null default 0,
  created_at     timestamptz not null default now(),
  check (event_selesai is null or event_mulai is null or event_selesai > event_mulai)
);
create index if not exists tryouts_status_idx on public.tryouts (status, tipe);

-- Soal. Tidak bisa dibaca peserta langsung; diambil lewat RPC tanpa kunci.
create table if not exists public.soal (
  id          bigint generated always as identity primary key,
  tryout_id   bigint not null references public.tryouts(id) on delete cascade,
  urutan      integer not null default 0,
  kategori    text not null check (kategori in ('TWK', 'TIU', 'TKP')),
  topik       text,
  teks        text not null,
  media       text,            -- URL gambar (Storage 'soal') atau markup SVG
  opsi        jsonb not null,  -- ["A", "B", "C", "D", "E"]
  kunci       integer,         -- TWK/TIU: indeks 0–4
  skor        jsonb,           -- TKP: [1..5] per opsi
  pembahasan  text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  check (jsonb_typeof(opsi) = 'array' and jsonb_array_length(opsi) between 2 and 5),
  check ((kategori = 'TKP' and jsonb_typeof(skor) = 'array') or (kategori <> 'TKP' and kunci is not null))
);
create index if not exists soal_tryout_idx on public.soal (tryout_id, kategori, urutan);

-- Langganan Premium berbatas waktu.
create table if not exists public.subscriptions (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  paket       text not null check (paket in ('1bulan', '3bulan', 'manual')),
  mulai       timestamptz not null default now(),
  berakhir    timestamptz not null,
  status      text not null default 'aktif' check (status in ('aktif', 'dicabut')),
  sumber      text,
  created_at  timestamptz not null default now(),
  check (berakhir > mulai)
);
create index if not exists subscriptions_user_idx on public.subscriptions (user_id, berakhir);

-- Pendaftaran/akses per TO: 'event' (gratis, terbatas), 'beli' dan 'admin' (penuh).
create table if not exists public.registrations (
  user_id     uuid not null references public.profiles(id) on delete cascade,
  tryout_id   bigint not null references public.tryouts(id) on delete cascade,
  sumber      text not null check (sumber in ('event', 'beli', 'admin')),
  platform    text,
  akun        text,
  bukti       text[],          -- path screenshot di bucket 'bukti'
  status      text not null default 'ok' check (status in ('ok', 'cabut')),
  created_at  timestamptz not null default now(),
  primary key (user_id, tryout_id, sumber)
);
create index if not exists registrations_tryout_idx on public.registrations (tryout_id);

-- Pengerjaan TO. Nilai dihitung oleh fungsi kumpulkan().
create table if not exists public.attempts (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  tryout_id   bigint not null references public.tryouts(id) on delete cascade,
  mulai       timestamptz not null default now(),
  selesai     timestamptz,
  jawaban     jsonb,           -- {"<id soal>": indeks opsi}
  skor        jsonb            -- {w,i,k,tot,ok,mw,mi,mk}
);
create index if not exists attempts_tryout_idx on public.attempts (tryout_id, user_id);

-- Diskon yang diatur admin, tampil untuk semua pengunjung.
create table if not exists public.discounts (
  id          bigint generated always as identity primary key,
  nama        text not null,
  target      text not null check (target in ('premium_1', 'premium_3', 'to', 'semua')),
  jenis       text not null check (jenis in ('nominal', 'persen')),
  nilai       integer not null check (nilai > 0),
  mulai       timestamptz,
  selesai     timestamptz,
  aktif       boolean not null default true,
  created_at  timestamptz not null default now(),
  check (jenis <> 'persen' or nilai <= 100)
);

-- Pesanan: tambah jenis Premium dan per TO.
alter table public.orders add column if not exists jenis text not null default 'paket';
alter table public.orders add column if not exists tryout_id bigint references public.tryouts(id) on delete set null;
alter table public.orders add column if not exists bulan integer;
alter table public.orders add column if not exists harga integer;
alter table public.orders add column if not exists diskon integer not null default 0;
do $$ begin
  alter table public.orders add constraint orders_jenis_check check (jenis in ('paket', 'premium', 'to'));
exception when duplicate_object then null; end $$;


-- ---------------------------------------------------------------------
-- 2. Fungsi hak akses
-- ---------------------------------------------------------------------

-- Akhir Premium yang sedang aktif (null jika tidak aktif).
create or replace function public.premium_sampai(uid uuid default auth.uid())
returns timestamptz language sql stable security definer set search_path to 'public' as $$
  select max(berakhir) from public.subscriptions
  where user_id = uid and status = 'aktif' and mulai <= now() and berakhir > now();
$$;

-- Akses penuh (soal, pembahasan, peringkat, analisis) ke satu TO.
create or replace function public.akses_penuh(tid bigint, uid uuid default auth.uid())
returns boolean language sql stable security definer set search_path to 'public' as $$
  select uid is not null and (
    exists (select 1 from public.admins where user_id = uid)
    or exists (select 1 from public.registrations r
               where r.user_id = uid and r.tryout_id = tid and r.sumber in ('beli', 'admin') and r.status = 'ok')
    or exists (select 1 from public.tryouts t join public.subscriptions s
                 on s.user_id = uid and s.status = 'aktif'
               where t.id = tid and (
                 -- TO arsip yang dibuka untuk semua Premium aktif
                 (t.premium_all and s.mulai <= now() and s.berakhir > now())
                 -- TO yang diadakan dalam periode langganan
                 or (coalesce(t.event_mulai, t.created_at) <= s.berakhir
                     and coalesce(t.event_selesai, t.event_mulai, t.created_at) >= s.mulai))));
$$;

-- Boleh mengerjakan: akses penuh, atau terdaftar event gratis selama periode event.
create or replace function public.boleh_kerjakan(tid bigint, uid uuid default auth.uid())
returns boolean language sql stable security definer set search_path to 'public' as $$
  select uid is not null
    and exists (select 1 from public.tryouts t where t.id = tid
                and (t.status = 'terbit' or exists (select 1 from public.admins where user_id = uid)))
    and (public.akses_penuh(tid, uid)
         or exists (select 1 from public.registrations r join public.tryouts t on t.id = r.tryout_id
                    where r.user_id = uid and r.tryout_id = tid and r.sumber = 'event' and r.status = 'ok'
                      and now() <= coalesce(t.event_selesai, now())));
$$;

-- Status Premium akun yang sedang masuk.
create or replace function public.status_premium()
returns jsonb language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object(
    'aktif', public.premium_sampai() is not null,
    'berakhir', public.premium_sampai(),
    'paket', (select paket from public.subscriptions where user_id = auth.uid() and status = 'aktif'
              and mulai <= now() and berakhir > now() order by berakhir desc limit 1),
    'mulai', (select min(mulai) from public.subscriptions where user_id = auth.uid() and status = 'aktif'
              and berakhir > now()));
$$;


-- ---------------------------------------------------------------------
-- 3. RPC untuk peserta
-- ---------------------------------------------------------------------

-- Daftar TO terbit beserta status akun yang sedang masuk.
create or replace function public.daftar_to()
returns table (
  id bigint, nama text, tipe text, tipe_efektif text, batch integer,
  event_mulai timestamptz, event_selesai timestamptz, durasi integer, status text,
  premium_all boolean, link text, urutan integer,
  n_twk integer, n_tiu integer, n_tkp integer,
  terdaftar boolean, status_daftar text, dibeli boolean, penuh boolean, boleh boolean,
  selesai integer, berjalan bigint, terbaik jsonb
) language sql stable security definer set search_path to 'public' as $$
  select t.id, t.nama, t.tipe,
    case when t.tipe = 'mingguan' and t.event_selesai is not null and now() > t.event_selesai then 'biasa' else t.tipe end,
    t.batch, t.event_mulai, t.event_selesai, t.durasi, t.status, t.premium_all, t.link, t.urutan,
    (select count(*) from public.soal s where s.tryout_id = t.id and s.kategori = 'TWK')::int,
    (select count(*) from public.soal s where s.tryout_id = t.id and s.kategori = 'TIU')::int,
    (select count(*) from public.soal s where s.tryout_id = t.id and s.kategori = 'TKP')::int,
    exists (select 1 from public.registrations r where r.user_id = auth.uid() and r.tryout_id = t.id and r.sumber = 'event'),
    (select r.status from public.registrations r where r.user_id = auth.uid() and r.tryout_id = t.id and r.sumber = 'event'),
    exists (select 1 from public.registrations r where r.user_id = auth.uid() and r.tryout_id = t.id
            and r.sumber in ('beli', 'admin') and r.status = 'ok'),
    coalesce(public.akses_penuh(t.id), false),
    coalesce(public.boleh_kerjakan(t.id), false),
    (select count(*) from public.attempts a where a.user_id = auth.uid() and a.tryout_id = t.id and a.selesai is not null)::int,
    (select a.id from public.attempts a where a.user_id = auth.uid() and a.tryout_id = t.id and a.selesai is null
     order by a.mulai desc limit 1),
    (select a.skor from public.attempts a where a.user_id = auth.uid() and a.tryout_id = t.id and a.selesai is not null
     order by (a.skor->>'tot')::int desc limit 1)
  from public.tryouts t
  where t.status = 'terbit' or public.is_admin()
  order by (t.tipe = 'mingguan' and coalesce(t.event_selesai, now()) >= now()) desc,
           t.event_mulai desc nulls last, t.batch desc nulls last, t.urutan, t.id;
$$;

-- Daftar TO Mingguan gratis dengan bukti screenshot.
create or replace function public.daftar_event(tid bigint, p_platform text, p_akun text, p_bukti text[])
returns void language plpgsql security definer set search_path to 'public' as $$
declare t public.tryouts;
begin
  if auth.uid() is null then raise exception 'Masuk dulu untuk mendaftar.'; end if;
  select * into t from public.tryouts where id = tid and status = 'terbit';
  if not found then raise exception 'TO tidak ditemukan.'; end if;
  if t.tipe <> 'mingguan' or t.event_mulai is null or t.event_selesai is null
     or now() < t.event_mulai or now() > t.event_selesai then
    raise exception 'Pendaftaran gratis TO ini sedang tidak dibuka.';
  end if;
  if coalesce(array_length(p_bukti, 1), 0) < 1 then raise exception 'Lampirkan screenshot bukti.'; end if;
  if exists (select 1 from unnest(p_bukti) b where split_part(b, '/', 1) <> auth.uid()::text) then
    raise exception 'Bukti tidak valid.';
  end if;
  insert into public.registrations (user_id, tryout_id, sumber, platform, akun, bukti)
  values (auth.uid(), tid, 'event', left(p_platform, 40), left(p_akun, 80), p_bukti)
  on conflict (user_id, tryout_id, sumber) do update
    set platform = excluded.platform, akun = excluded.akun, bukti = excluded.bukti
    where public.registrations.status = 'ok';
end $$;

-- Menghitung nilai di server. Jawaban: {"<id soal>": indeks}.
create or replace function public.kumpulkan(att bigint, p_jawaban jsonb)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare a public.attempts; r public.soal; w int := 0; i int := 0; k int := 0;
        mw int; mi int; mk int; pick int; v text; res jsonb;
begin
  select * into a from public.attempts where id = att and user_id = auth.uid();
  if not found then raise exception 'Pengerjaan tidak ditemukan.'; end if;
  if a.selesai is not null then return a.skor || jsonb_build_object('penuh', public.akses_penuh(a.tryout_id)); end if;
  if jsonb_typeof(coalesce(p_jawaban, '{}'::jsonb)) <> 'object' then p_jawaban := '{}'::jsonb; end if;
  for r in select * from public.soal where tryout_id = a.tryout_id loop
    v := p_jawaban ->> (r.id::text);
    pick := case when v ~ '^[0-9]$' then v::int else null end;
    if pick is null then continue; end if;
    if r.kategori = 'TKP' then
      if pick < jsonb_array_length(r.skor) then k := k + (r.skor ->> pick)::int; end if;
    elsif pick = r.kunci then
      if r.kategori = 'TWK' then w := w + 5; else i := i + 5; end if;
    end if;
  end loop;
  select count(*) filter (where kategori = 'TWK') * 5, count(*) filter (where kategori = 'TIU') * 5,
         count(*) filter (where kategori = 'TKP') * 5
    into mw, mi, mk from public.soal where tryout_id = a.tryout_id;
  res := jsonb_build_object('w', w, 'i', i, 'k', k, 'tot', w + i + k, 'mw', mw, 'mi', mi, 'mk', mk,
    'ok', (mw = 0 or w >= ceil(65.0 / 150 * mw - 1e-6))
      and (mi = 0 or i >= ceil(80.0 / 175 * mi - 1e-6))
      and (mk = 0 or k >= ceil(166.0 / 225 * mk - 1e-6)));
  update public.attempts set selesai = now(), jawaban = p_jawaban, skor = res where id = att;
  return res || jsonb_build_object('penuh', public.akses_penuh(a.tryout_id));
end $$;

-- Mulai atau lanjutkan pengerjaan. Soal dikirim TANPA kunci, skor, dan pembahasan.
create or replace function public.mulai_tryout(tid bigint)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare t public.tryouts; a public.attempts; penuh boolean;
begin
  if auth.uid() is null then raise exception 'Masuk dulu untuk mengerjakan.'; end if;
  select * into t from public.tryouts where id = tid;
  if not found or not public.boleh_kerjakan(tid) then raise exception 'Kamu belum punya akses ke TO ini.'; end if;
  penuh := public.akses_penuh(tid);
  select * into a from public.attempts where user_id = auth.uid() and tryout_id = tid and selesai is null
    order by mulai desc limit 1;
  if found and a.mulai + make_interval(mins => t.durasi + 2) < now() then
    perform public.kumpulkan(a.id, coalesce(a.jawaban, '{}'::jsonb));
    a := null;
  end if;
  if a.id is null then
    if not penuh and exists (select 1 from public.attempts where user_id = auth.uid() and tryout_id = tid and selesai is not null) then
      raise exception 'TO gratis ini sudah kamu kerjakan. Beli TO ini atau Premium untuk mengerjakan ulang.';
    end if;
    insert into public.attempts (user_id, tryout_id) values (auth.uid(), tid) returning * into a;
  end if;
  return jsonb_build_object('attempt', a.id, 'mulai', a.mulai, 'durasi', t.durasi, 'nama', t.nama,
    'penuh', penuh, 'jawaban', coalesce(a.jawaban, '{}'::jsonb),
    'soal', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'kategori', s.kategori, 'topik', s.topik,
               'teks', s.teks, 'media', s.media, 'opsi', s.opsi)
             order by case s.kategori when 'TWK' then 1 when 'TIU' then 2 else 3 end, s.urutan, s.id), '[]'::jsonb)
             from public.soal s where s.tryout_id = tid));
end $$;

-- Simpan jawaban sementara (agar bisa dilanjutkan di perangkat lain).
create or replace function public.simpan_jawaban(att bigint, p_jawaban jsonb)
returns void language sql security definer set search_path to 'public' as $$
  update public.attempts set jawaban = p_jawaban
  where id = att and user_id = auth.uid() and selesai is null and jsonb_typeof(p_jawaban) = 'object';
$$;

-- Pembahasan (kunci, skor TKP, penjelasan) hanya untuk pemilik akses penuh.
create or replace function public.pembahasan(att bigint)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare a public.attempts;
begin
  select * into a from public.attempts where id = att and user_id = auth.uid();
  if not found or a.selesai is null then raise exception 'Pengerjaan belum selesai.'; end if;
  if not public.akses_penuh(a.tryout_id) then raise exception 'TERKUNCI'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'kunci', s.kunci, 'skor', s.skor,
            'pembahasan', s.pembahasan)), '[]'::jsonb) from public.soal s where s.tryout_id = a.tryout_id);
end $$;

-- Peringkat per TO (skor terbaik tiap peserta) hanya untuk pemilik akses penuh.
create or replace function public.peringkat(tid bigint)
returns table (peringkat integer, nama text, w integer, i integer, k integer, tot integer, ok boolean, saya boolean)
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not public.akses_penuh(tid) then raise exception 'TERKUNCI'; end if;
  return query
  with best as (
    select distinct on (a.user_id) a.user_id, (a.skor->>'w')::int bw, (a.skor->>'i')::int bi,
      (a.skor->>'k')::int bk, (a.skor->>'tot')::int bt, (a.skor->>'ok')::boolean bo, a.selesai
    from public.attempts a
    where a.tryout_id = tid and a.selesai is not null and a.skor is not null
    order by a.user_id, (a.skor->>'tot')::int desc, (a.skor->>'k')::int desc, a.selesai)
  select (row_number() over (order by b.bt desc, b.bk desc, b.selesai))::int, p.username,
         b.bw, b.bi, b.bk, b.bt, b.bo, b.user_id = auth.uid()
  from best b join public.profiles p on p.id = b.user_id
  order by 1 limit 300;
end $$;


-- ---------------------------------------------------------------------
-- 4. RPC untuk admin
-- ---------------------------------------------------------------------

-- Setujui atau tolak pesanan (paket lama, Premium, atau per TO).
create or replace function public.putuskan_pesanan(p_kode text, p_status text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare o public.orders; awal timestamptz;
begin
  if not public.is_admin() then raise exception 'Khusus admin.'; end if;
  if p_status not in ('lunas', 'ditolak') then raise exception 'Status tidak valid.'; end if;
  select * into o from public.orders where kode = p_kode for update;
  if not found then raise exception 'Pesanan tidak ditemukan.'; end if;
  if o.status <> 'menunggu' then raise exception 'Pesanan sudah diproses.'; end if;
  if p_status = 'lunas' then
    if o.jenis = 'premium' then
      select greatest(now(), coalesce(max(berakhir), now())) into awal
        from public.subscriptions where user_id = o.user_id and status = 'aktif';
      insert into public.subscriptions (user_id, paket, mulai, berakhir, sumber)
      values (o.user_id, case when o.bulan = 3 then '3bulan' else '1bulan' end, awal,
              awal + make_interval(months => coalesce(o.bulan, 1)), 'pesanan ' || o.kode);
    elsif o.jenis = 'to' then
      insert into public.registrations (user_id, tryout_id, sumber) values (o.user_id, o.tryout_id, 'beli')
      on conflict (user_id, tryout_id, sumber) do update set status = 'ok';
    else
      insert into public.akses (user_id, paket, sumber)
      select o.user_id, p, 'pesanan' from unnest(o.paket) p on conflict do nothing;
    end if;
  end if;
  update public.orders set status = p_status where id = o.id;
end $$;

-- Pindahkan TO Mingguan menjadi TO Biasa.
create or replace function public.jadikan_biasa(tid bigint)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not public.is_admin() then raise exception 'Khusus admin.'; end if;
  update public.tryouts set tipe = 'biasa',
    event_selesai = case when event_selesai is not null and event_selesai > now() then now() else event_selesai end
  where id = tid;
end $$;


-- ---------------------------------------------------------------------
-- 5. Hak eksekusi fungsi
-- ---------------------------------------------------------------------

revoke execute on function public.premium_sampai(uuid), public.akses_penuh(bigint, uuid),
  public.boleh_kerjakan(bigint, uuid), public.status_premium(), public.daftar_to(),
  public.daftar_event(bigint, text, text, text[]), public.kumpulkan(bigint, jsonb),
  public.mulai_tryout(bigint), public.simpan_jawaban(bigint, jsonb), public.pembahasan(bigint),
  public.peringkat(bigint), public.putuskan_pesanan(text, text), public.jadikan_biasa(bigint)
  from public, anon;
grant execute on function public.daftar_to() to anon, authenticated;
grant execute on function public.status_premium(), public.daftar_event(bigint, text, text, text[]),
  public.kumpulkan(bigint, jsonb), public.mulai_tryout(bigint), public.simpan_jawaban(bigint, jsonb),
  public.pembahasan(bigint), public.peringkat(bigint), public.putuskan_pesanan(text, text),
  public.jadikan_biasa(bigint), public.akses_penuh(bigint, uuid), public.premium_sampai(uuid)
  to authenticated;


-- ---------------------------------------------------------------------
-- 6. Aturan akses (RLS)
-- ---------------------------------------------------------------------

alter table public.tryouts       enable row level security;
alter table public.soal          enable row level security;
alter table public.subscriptions enable row level security;
alter table public.registrations enable row level security;
alter table public.attempts      enable row level security;
alter table public.discounts     enable row level security;

-- tryouts: peserta melihat yang terbit; admin mengelola.
drop policy if exists "lihat tryout terbit" on public.tryouts;
create policy "lihat tryout terbit" on public.tryouts for select using (status = 'terbit' or is_admin());
drop policy if exists "admin kelola tryout" on public.tryouts;
create policy "admin kelola tryout" on public.tryouts for all using (is_admin()) with check (is_admin());

-- soal: HANYA admin. Peserta mengambil soal lewat mulai_tryout() tanpa kunci.
drop policy if exists "admin kelola soal" on public.soal;
create policy "admin kelola soal" on public.soal for all using (is_admin()) with check (is_admin());

-- subscriptions: lihat milik sendiri; admin mengelola.
drop policy if exists "lihat langganan sendiri" on public.subscriptions;
create policy "lihat langganan sendiri" on public.subscriptions for select using (auth.uid() = user_id or is_admin());
drop policy if exists "admin kelola langganan" on public.subscriptions;
create policy "admin kelola langganan" on public.subscriptions for all using (is_admin()) with check (is_admin());

-- registrations: lihat milik sendiri; daftar lewat daftar_event(); admin mengelola.
drop policy if exists "lihat pendaftaran sendiri" on public.registrations;
create policy "lihat pendaftaran sendiri" on public.registrations for select using (auth.uid() = user_id or is_admin());
drop policy if exists "admin kelola pendaftaran" on public.registrations;
create policy "admin kelola pendaftaran" on public.registrations for all using (is_admin()) with check (is_admin());

-- attempts: lihat milik sendiri; tulis hanya lewat RPC; admin mengelola.
drop policy if exists "lihat pengerjaan sendiri" on public.attempts;
create policy "lihat pengerjaan sendiri" on public.attempts for select using (auth.uid() = user_id or is_admin());
drop policy if exists "admin kelola pengerjaan" on public.attempts;
create policy "admin kelola pengerjaan" on public.attempts for all using (is_admin()) with check (is_admin());

-- discounts: diskon aktif terlihat semua orang; admin mengelola.
drop policy if exists "lihat diskon aktif" on public.discounts;
create policy "lihat diskon aktif" on public.discounts for select using (aktif or is_admin());
drop policy if exists "admin kelola diskon" on public.discounts;
create policy "admin kelola diskon" on public.discounts for all using (is_admin()) with check (is_admin());

-- hasil (peringkat lama Paket 1–5): kini hanya admin. Peringkat baru lewat peringkat().
drop policy if exists "peserta lihat peringkat" on public.hasil;
create policy "peserta lihat peringkat" on public.hasil for select using (is_admin());


-- ---------------------------------------------------------------------
-- 7. Storage: gambar soal (publik dibaca, hanya admin menulis)
-- ---------------------------------------------------------------------

insert into storage.buckets (id, name, public) values ('soal', 'soal', true) on conflict (id) do nothing;
drop policy if exists "admin unggah gambar soal" on storage.objects;
create policy "admin unggah gambar soal" on storage.objects for insert with check (bucket_id = 'soal' and is_admin());
drop policy if exists "admin ubah gambar soal" on storage.objects;
create policy "admin ubah gambar soal" on storage.objects for update using (bucket_id = 'soal' and is_admin());
drop policy if exists "admin hapus gambar soal" on storage.objects;
create policy "admin hapus gambar soal" on storage.objects for delete using (bucket_id = 'soal' and is_admin());


-- ---------------------------------------------------------------------
-- 8. Pengaturan harga awal (tidak menimpa yang sudah ada)
-- ---------------------------------------------------------------------

insert into public.setelan (key, value) values
  ('harga_p1', '50000'::jsonb),   -- Premium 1 bulan
  ('harga_p3', '120000'::jsonb),  -- Premium 3 bulan
  ('harga_to', '30000'::jsonb)    -- per TO
on conflict (key) do nothing;


-- ---------------------------------------------------------------------
-- 9. Izin tabel dasar (RLS di atas tetap menyaring baris yang boleh)
-- ---------------------------------------------------------------------

grant select on public.tryouts, public.discounts to anon;
grant select, insert, update, delete on public.tryouts, public.soal, public.subscriptions,
  public.registrations, public.attempts, public.discounts to authenticated;
grant select, insert, update on public.orders to authenticated;
-- is_admin() dipakai di policy yang juga dibaca pengunjung tanpa login; hasilnya false untuk mereka.
grant execute on function public.is_admin() to anon;


-- ---------------------------------------------------------------------
-- 10. Latihan per topik dari database (khusus Premium)
-- ---------------------------------------------------------------------

-- Jumlah soal per kategori/topik (tanpa isi soal), untuk ditampilkan ke semua.
create or replace function public.latihan_info()
returns table (kategori text, topik text, n integer)
language sql stable security definer set search_path to 'public' as $$
  select s.kategori, coalesce(s.topik, ''), count(distinct (s.teks, coalesce(s.media, '')))::int
  from public.soal s join public.tryouts t on t.id = s.tryout_id
  where t.status = 'terbit'
  group by 1, 2;
$$;

-- Soal latihan acak beserta kunci dan pembahasan, hanya untuk Premium aktif dan admin.
create or replace function public.latihan_soal(p_kategori text, p_topik text, p_n integer)
returns jsonb language plpgsql volatile security definer set search_path to 'public' as $$
begin
  if auth.uid() is null or (public.premium_sampai() is null and not public.is_admin()) then
    raise exception 'Latihan per topik khusus pengguna Premium.';
  end if;
  return (select coalesce(jsonb_agg(x), '[]'::jsonb) from (
    select jsonb_build_object('kategori', s.kategori, 'topik', s.topik, 'teks', s.teks, 'media', s.media,
             'opsi', s.opsi, 'kunci', s.kunci, 'skor', s.skor, 'pembahasan', s.pembahasan) x
    from (select distinct on (s.teks, coalesce(s.media, '')) s.* from public.soal s join public.tryouts t on t.id = s.tryout_id
          where t.status = 'terbit' and (p_kategori is null or s.kategori = p_kategori)
            and (p_topik is null or s.topik = p_topik)
          order by s.teks, coalesce(s.media, ''), random()) s
    order by random() limit least(greatest(coalesce(p_n, 10), 1), 120)) q);
end $$;

revoke execute on function public.latihan_info(), public.latihan_soal(text, text, integer) from public;
grant execute on function public.latihan_info() to anon, authenticated;
grant execute on function public.latihan_soal(text, text, integer) to authenticated;
