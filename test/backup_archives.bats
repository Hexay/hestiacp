#!/usr/bin/env bats

# v-backup-user must not count a broken archive as a good backup. Runs the real
# script on a small fixture, without root or an installed Hestia.

load 'test_helper/bats-support/load'
load 'test_helper/bats-assert/load'
load 'test_helper/bats-file/load'

setup() {
	export HESTIA="$BATS_TEST_TMPDIR/hestia"
	export backup_dir="$BATS_TEST_TMPDIR/backup" home_dir="$BATS_TEST_TMPDIR/home"
	export sent_mails="$BATS_TEST_TMPDIR/sent-mails"
	backup_mocks="$BATS_TEST_TMPDIR/backup-mocks.sh"
	user_data="$HESTIA/data/users/alice"
	old_backup="$backup_dir/alice.2026-01-01_00-00-00.tar"
	mkdir -p "$HESTIA"/{bin,conf,data/queue,log,php/bin,web/inc} "$user_data"/{mail,ssl} \
		"$HESTIA/data/users/admin" "$HESTIA/data/templates/web/nginx/php-fpm" "$HESTIA/data/templates/web/php-fpm" \
		"$backup_dir" "$home_dir/alice"/{web/example.test/public_html,mail/example.test/info,conf/web/example.test,conf/mail/example.test,docs}
	chmod 755 "$backup_dir"
	ln -s "$BATS_TEST_DIRNAME/../func" "$HESTIA/func"

	printf '#!/bin/bash\nexit 0\n' > "$HESTIA/bin/v-log-action"
	printf '#!/bin/bash\ncat >> "$sent_mails"\n' > "$HESTIA/web/inc/mail-wrapper.php"
	# Only the object parser is used, it gets the line of a trusted file
	printf '#!/bin/bash\n[ "$2" != line-shell ] || echo "$3"\n' > "$HESTIA/php/bin/php"
	chmod +x "$HESTIA/bin/v-log-action" "$HESTIA/web/inc/mail-wrapper.php" "$HESTIA/php/bin/php"

	echo "CONTACT='admin@example.com'" > "$HESTIA/data/users/admin/user.conf"
	printf "%s\n" "BACKUPS='1'" "CONTACT='alice@example.com'" "U_BACKUPS='1'" "SUSPENDED='no'" > "$user_data/user.conf"
	echo "DOMAIN='example.test' TPL='default' BACKEND='default' SSL='no' PROXY='' SUSPENDED='no'" > "$user_data/web.conf"
	echo "DOMAIN='example.test' SUSPENDED='no'" > "$user_data/mail.conf"
	echo "ACCOUNT='info' SUSPENDED='no'" > "$user_data/mail/example.test.conf"
	echo "DB='alice_shop' DBUSER='alice_shop' HOST='localhost' TYPE='mysql' SUSPENDED='no'" > "$user_data/db.conf"
	touch "$home_dir/alice/conf/web/example.test/nginx.conf" "$home_dir/alice/conf/mail/example.test/dkim.pem"
	head -c 300000 /dev/urandom > "$home_dir/alice/web/example.test/public_html/photo.jpg"
	head -c 300000 /dev/urandom > "$home_dir/alice/mail/example.test/info/message"
	head -c 300000 /dev/urandom > "$home_dir/alice/docs/file"

	cat > "$backup_mocks" <<'EOF'
# Redirect the installed bootstrap path and the fixed folders into the fixture.
source() {
	case $1 in
		/etc/hestiacp/hestia.conf) return ;;
	esac
	builtin source "$@"
	case $1 in
		*/func/main.sh)
			HOMEDIR="$home_dir"
			BACKUP="$backup_dir"
			# No waiting for a lower load, but time for a user to delete a file
			check_backup_conditions() { rm -f "$home_dir/alice/vanishing"; }
			;;
		*/func/db.sh)
			get_mysql_disk_usage() { usage=1; }
			dump_mysql_database() { head -c 300000 /dev/urandom > "$dump"; }
			;;
	esac
}
chown() { :; }
pgrep() { return 1; }

# Compress only a part and fail, as on a full disk
break_compressor() {
	local arg out=/dev/stdout in=/dev/stdin
	for arg in "$@"; do
		[[ "$arg" == -* ]] || { in="$arg" out="$arg.partial"; }
	done
	head -c 1000 "$in" > "$out"
	echo "No space left on device" >&2
	return 1
}
gzip() { if [ "$broken" = compressor ]; then break_compressor "$@"; else command gzip "$@"; fi; }
pzstd() { if [ "$broken" = compressor ]; then break_compressor "$@"; else command pzstd "$@"; fi; }
tar() {
	command tar "$@" || return
	# Not for the outer archive
	[[ "$*" != *-cpf-* ]] || [ -z "$tar_status" ] || { printf '%s\n' "$tar_errors" >&2; return "$tar_status"; }
}
EOF
}

# Usage: use_backup gzip|zstd web|mail|db|user...
use_backup() {
	echo "Backup of $*"
	local mode="$1"
	shift
	printf "%s\n" "ROOT_USER='admin'" "BACKUP_SYSTEM='local'" "BACKUP_MODE='$mode'" > "$HESTIA/conf/hestia.conf"
	echo "USER='*'" > "$user_data/backup-excludes.conf"
	local part
	for part in "$@"; do
		case $part in
			web) printf "%s\n" "WEB_SYSTEM='nginx'" "WEB_BACKEND='php-fpm'" >> "$HESTIA/conf/hestia.conf" ;;
			mail) echo "MAIL_SYSTEM='exim4'" >> "$HESTIA/conf/hestia.conf" ;;
			db) echo "DB_SYSTEM='mysql'" >> "$HESTIA/conf/hestia.conf" ;;
			user) rm "$user_data/backup-excludes.conf" ;;
		esac
	done
	rm -f "$backup_dir"/*.tar "$sent_mails"
	echo 'good backup' > "$old_backup"
	echo "$HESTIA/bin/v-backup-user alice yes >> $HESTIA/log/backup.log 2>&1" > "$HESTIA/data/queue/backup.pipe"
}

run_backup() {
	run env BASH_ENV="$backup_mocks" "$@" bash "$BATS_TEST_DIRNAME/../bin/v-backup-user" alice no
}

assert_backup_stopped() {
	assert_failure 21
	assert_file_exist "$old_backup"
	# Neither a new backup nor temporary files are left
	run ls "$backup_dir"
	assert_output "$(printf '%s\n' "$(basename "$old_backup")" alice.log)"
	run cat "$HESTIA/data/queue/backup.pipe"
	refute_output
	run cat "$sent_mails"
	assert_output --partial "$1"
	assert_output --partial "$2"
}

assert_broken_compressor_stops() {
	local mode
	for mode in gzip zstd; do
		use_backup "$mode" "$1"
		run_backup broken=compressor
		assert_backup_stopped "$2" 'No space left on device'
	done
}

@test "Backup: keep the old backup if a web archive is incomplete" {
	assert_broken_compressor_stops web 'web domain example.test'
}

@test "Backup: keep the old backup if a mail archive is incomplete" {
	assert_broken_compressor_stops mail 'mail domain example.test'
}

@test "Backup: keep the old backup if a database archive is incomplete" {
	assert_broken_compressor_stops db 'database alice_shop'
}

@test "Backup: keep the old backup if the archive of a user directory is incomplete" {
	assert_broken_compressor_stops user 'user directory docs'
}

@test "Backup: keep the old backup if tar can't read a file" {
	use_backup gzip web
	run_backup tar_status=2 tar_errors='tar: ./photo.jpg: Cannot open: Permission denied'
	assert_backup_stopped 'web domain example.test' './photo.jpg: Cannot open: Permission denied'
}

@test "Backup: warnings about changing files don't hide the error in the email" {
	local i errors=''
	for i in {1..20}; do
		errors+="tar: ./cache/$i: file changed as we read it"$'\n'
		errors+="tar: ./cache/$i: File removed before we read it"$'\n'
		errors+="tar: ./cache/$i: File shrank by 10 bytes; padding with zeros"$'\n'
		errors+="tar: ./cache/$i: socket ignored"$'\n'
	done
	use_backup gzip web
	run_backup tar_status=2 tar_errors="${errors}tar: ./photo.jpg: Cannot open: Permission denied"
	# The log keeps them
	assert_output --partial './cache/20: file changed as we read it'
	assert_backup_stopped 'web domain example.test' './photo.jpg: Cannot open: Permission denied'
	refute_output --partial './cache/'
}

@test "Backup: files that change or vanish don't stop the backup" {
	use_backup gzip web mail db user
	touch "$home_dir/alice/vanishing"
	run_backup tar_status=1 tar_errors='tar: ./photo.jpg: file changed as we read it'
	assert_success
	assert_output --partial 'photo.jpg'
	assert_file_not_exist "$old_backup"
	assert_file_not_exist "$sent_mails"
}

@test "Backup: all archives are complete" {
	local mode ext unpack="$BATS_TEST_TMPDIR/unpack"
	for mode in gzip zstd; do
		use_backup "$mode" web mail db user
		run_backup
		assert_success
		assert_file_not_exist "$old_backup"

		rm -rf "$unpack"
		mkdir "$unpack"
		tar -xf "$backup_dir"/alice.*.tar -C "$unpack"
		ext=gz
		[ "$mode" != zstd ] || ext=zst
		assert_file_exist "$unpack/db/alice_shop/alice_shop.mysql.sql.$ext"
		assert_file_not_exist "$unpack/db/alice_shop/alice_shop.mysql.sql"
		"$mode" -t "$unpack/db/alice_shop/alice_shop.mysql.sql.$ext"
		tar -xOf "$unpack/web/example.test/domain_data.tar.$ext" ./public_html/photo.jpg \
			| cmp - "$home_dir/alice/web/example.test/public_html/photo.jpg"
		tar -xOf "$unpack/mail/example.test/accounts.tar.$ext" info/message \
			| cmp - "$home_dir/alice/mail/example.test/info/message"
		tar -xOf "$unpack/user_dir/docs.tar.$ext" docs/file | cmp - "$home_dir/alice/docs/file"
	done
}
