<table>
  <tr>
    <td><img src="images/backup-postgres.png"></td>
    <td><img width="800" src="images/notification.png"></td>
  </tr>
</table>

Simple **bash scripts** for creating **backups** and sending them to Telegram.

# 🔩 Running scripts

To use **any** script, make the file **executable**:

```bash
chmod +x backup-folder.sh
chmod +x backup-docker-volume.sh
chmod +x backup-docker-postgres.sh
```

## 📁 Backup folder

You must specify the **backup name** and **path** to the directory.

**Usage:**

```bash
backup-folder.sh <backup_name> <directory_path>
```

**Examples:**

```bash
backup-folder.sh Name ./images
backup-folder.sh "Few words" /var/log/nginx
```

## 🗳️ Backup volume (Docker)

You must specify the **volume name**. The script will **automatically** check if it **exists**.

**Usage:**

```bash
backup-docker-volume.sh <docker_volume>
```

**Examples:**

```bash
backup-docker-volume.sh pg-data
backup-docker-volume.sh random-volume  # Docker volume does not exist: random-volume
```

> [!NOTE]
> The script saves the **backup** to a temporary file, sends it to **Telegram** and removes the file.
>
> You can also send the **backup** directly to Telegram **without creating a temporary file**.
>
> Example **implementation**:
>
> ```bash
> # Creating & sending backup
> send_backup_stream() {
>   local timestamp archive_name size caption
>
>   timestamp="$(date '+%Y-%m-%d_%H-%M-%S')"
>   archive_name="${VOLUME_NAME// /_}_${timestamp}.tar.gz${AGE_PUBLIC_KEY:+.age}"
>
>   size="$(
>     docker run --rm --log-driver none \
>       -v "${VOLUME_NAME}:/data:ro" \
>       alpine \
>       tar -czf - -C /data . | encrypt_backup | wc -c
>   )"
>   info "Backup size: $size"
>
>   info "Creating and sending backup of Docker volume ${VOLUME_NAME}..."
>
>   caption="$(cat <<EOF
> 🟢 <b>Docker volume</b> backup completed <b>successfully</b>.
> ≡≡≡≡≡≡≡≡≡≡≡≡≡≡≡
> Volume: <b>${VOLUME_NAME}</b>
> Backup size: <b>$(numfmt --to=iec "$size")</b>
> EOF
> )"
>
>   if ! docker run --rm --log-driver none \
>     -v "${VOLUME_NAME}:/data:ro" \
>     alpine \
>     tar -czf - -C /data . | encrypt_backup | \
>   curl -sS -X POST \
>     "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendDocument" \
>     -F chat_id="$TELEGRAM_CHAT_ID" \
>     -F "document=@-;filename=${archive_name}" \
>     -F caption="$caption" \
>     -F parse_mode="HTML" \
>     > /dev/null
>   then
>     error "Docker volume backup failed"
>     return 1
>  fi
>
>   success "Backup sent successfully!"
> }
> ```

> [!CAUTION]
> When backing up a **directory** or a **Docker volume**, the data may be **actively modified** at the time of backup (for example by an application, service, or database).
>
> In such cases, the backup:
>
> - may contain partially written files
> - may become inconsistent
> - may fail to restore correctly later

## 🛢 Backup postgres (Docker)

You must specify the **container name** (or **id**), **database name**, and **user name**.

**Usage:**

```bash
backup-docker-postgres.sh <postgres_container> <db_name> <db_user>
```

**Examples:**

```bash
backup-docker-postgres.sh 5cee88979da6 my-database my-user
backup-docker-postgres.sh random-name db user  # Docker container does not exist: random-name
```

## ⚙️ Environment variables

You can set the **environment variables** in advance or specify them in the **.env** file next to the scripts.

```bash
TELEGRAM_BOT_TOKEN=
TELEGRAM_CHAT_ID=
AGE_PUBLIC_KEY=
```

If the **bot token** or **chat ID** is missing, the script will **automatically** ask you to enter it and save it to the **.env** file.
Enter the **public key** (age) to **encrypt** your backups or leave **AGE_PUBLIC_KEY** empty to create backups without encryption.

## 🔐 Backup encryption

The scripts use [**age**](https://github.com/FiloSottile/age) to **encrypt** backups.

To generate a **key pair**, run the following command on your computer.

```bash
age-keygen -o ~/backup-key.txt
```

Specify the **public key** printed by the command in **AGE_PUBLIC_KEY**.
Keep the **private key** (`~/backup-key.txt`) in a safe place.

To **decrypt** a backup, specify the **private key** and the **backup file**.

```bash
age -d -i ~/backup-key.txt -o backup.tar.gz backup.tar.gz.age
age -d -i ~/backup-key.txt -o backup.sql backup.sql.age
```

## 🖼️ Other images

<table align="center">
  <tr>
    <td><img src="images/backup-volume.png"></td>
  </tr>
  <tr>
    <td><img src="images/backup-folder.png"></td>
  </tr>
</table>
