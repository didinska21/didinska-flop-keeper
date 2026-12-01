# Pasang di VPS (pola tempel perintah)

Semua skrip di repo ini TANPA rahasia. Keystore dibuat lokal di VPS dari file
backup milik owner sendiri; mnemonic tidak pernah diketik, ditampilkan, atau
dikirim ke mana pun (bergerak file -> env var -> CLI, lalu file sumber di-shred).

## 1) Ambil repo + instal dependensi
```bash
cd ~ && git clone https://github.com/didinska21/didinska-flop-keeper.git flop-keeper
cd flop-keeper && bash install.sh
```
install.sh berhenti di "secret files missing" — itu WAJAR pada tahap ini
(dependensi + skrip sudah terpasang di ~/flop-agent).

## 2) Taruh file backup dompet di VPS
Ambil `wallet.json` dari ZIP backup FLOP (yang dibuat 26 Nov 2026) dan pindahkan
ke VPS sebagai:
```
~/flop-agent/wallet-source.json
```
(mis. lewat SFTP di aplikasi terminal yang sama.)

## 3) Buat keystore terenkripsi + verifikasi penuh
```bash
cd ~/flop-keeper && bash setup-wallet.sh && bash install.sh
```
setup-wallet.sh memeriksa alamat sumber, membuat wallet.password acak,
mengimpor keystore terenkripsi, memverifikasi alamat hasil =
5EZHiwMhEJc976bainudcyx34fRwA9zJHTBmQKpEoCFFrJ38, lalu men-shred file sumber.
install.sh kedua memverifikasi saldo/channel/voucher (baca-saja).

## 4) Run pertama (terawasi)
```bash
/root/flop-agent/flop-daily.sh; cat /root/flop-agent/status.json
```
Tempel balik isi status.json + baris log terakhir ke Potato untuk diverifikasi.

## 5) Jadwal harian (sesudah run pertama OK)
```cron
17 9 * * * /root/flop-agent/flop-daily.sh >/dev/null 2>&1
```
