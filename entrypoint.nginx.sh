#!/bin/sh
set -e

rm -rf /usr/share/nginx/html/*

ln -s /public/cert/squid-ca.crt /usr/share/nginx/html/squid-ca.crt
ln -s /public/install.sh /usr/share/nginx/html/install.sh
ln -s /public/uninstall.sh /usr/share/nginx/html/uninstall.sh

chown -R nginx:nginx /var/log/nginx

exec nginx -g "daemon off;"
