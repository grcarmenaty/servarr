# Official Nextcloud image plus the SMB client, for the media share from the
# servarr VM (docs/10).
#
# The exact version matters: both servers share one installation, and the first
# container with a newer version upgrades it. Never skip a major version.
# How to raise it: docs/10 "Upgrading Nextcloud".
FROM nextcloud:35.0.4-apache

RUN apt-get update \
 && apt-get install -y --no-install-recommends smbclient libsmbclient-dev \
 && pecl install smbclient \
 && docker-php-ext-enable smbclient \
 && rm -rf /var/lib/apt/lists/*

COPY site.config.php /usr/src/nextcloud/config/
