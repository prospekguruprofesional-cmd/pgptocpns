# PGPtocpns · Tryout Online SKD CPNS

Situs tryout SKD CPNS (TWK, TIU, TKP) dengan sistem CAT, event tryout gratis, pembelian paket, verifikasi admin, dan peringkat peserta. Situs berupa satu file `index.html` dan memakai [Supabase](https://supabase.com) sebagai database.

## Isi repository

| File | Kegunaan |
|---|---|
| `index.html` | Seluruh situs (tampilan, soal, dan logika) |
| `supabase/schema.sql` | Struktur database Supabase: tabel, aturan akses, fungsi, trigger, dan penyimpanan bukti |

## Memasang

### 1. Siapkan database Supabase

1. Buat proyek di Supabase (atau pakai yang sudah ada).
2. Buka **SQL Editor → New query**, tempel isi `supabase/schema.sql`, lalu klik **Run**. File ini aman dijalankan berulang kali.
3. Buka **Project Settings → API**, salin **Project URL** dan kunci **anon public**.
4. Di `index.html`, cari baris `const SB={url:'...',key:'...'}` dan isi dengan URL dan kunci tadi. Kunci anon memang dirancang untuk dipakai di browser dan aman diunggah ke repository publik, karena data dilindungi aturan akses di database.

### 2. Terbitkan di GitHub Pages

1. Unggah `index.html` ke repository ini.
2. Buka **Settings → Pages**, pilih **Deploy from a branch**, branch `main`, folder `/ (root)`, lalu **Save**.
3. Situs aktif di `https://<akun-github>.github.io/<nama-repository>/`.

### 3. Hubungkan alamat situs ke Supabase

Buka **Authentication → URL Configuration** di Supabase:

- **Site URL**: alamat GitHub Pages di atas.
- **Redirect URLs**: tambahkan alamat yang sama.

Tanpa ini, tautan konfirmasi email dan atur ulang kata sandi mengarah ke alamat yang salah.

### 4. Jadikan akunmu admin

1. Daftar di situs dengan email dan kata sandi, lalu konfirmasi lewat email.
2. Jalankan di SQL Editor (ganti emailnya):

   ```sql
   insert into public.admins (user_id)
   select id from auth.users where email = 'email-admin@contoh.com'
   on conflict do nothing;
   ```

3. Muat ulang situs. Menu **Admin** muncul di header (laptop) atau di kartu **Akun admin** pada halaman Profil (HP).

### 5. Isi pengaturan dari Panel admin

- **Info pembayaran**: rekening bank, e-wallet, catatan, dan gambar QRIS utuh beserta nama merchant dan NMID.
- **Pengaturan**: harga per paket, paket yang ditampilkan, dan penguncian premium.

## Struktur data

| Tabel | Isi |
|---|---|
| `profiles` | Biodata peserta, dibuat otomatis saat mendaftar |
| `admins` | Akun admin |
| `akses` | Paket premium yang dimiliki tiap peserta |
| `events`, `event_entries` | Event tryout gratis dan pesertanya |
| `hasil` | Skor terbaik tiap peserta per paket, untuk peringkat (termasuk skor event gratis) |
| `orders` | Pesanan pembelian paket dan statusnya |
| `setelan` | Pengaturan situs, info pembayaran, dan QRIS |
| bucket `bukti` | Screenshot bukti follow/repost dan bukti pembayaran (privat) |

Soal latihan disusun sendiri mengikuti kisi-kisi SKD, bukan soal resmi BKN.
