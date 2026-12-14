{{- define "app-config.router-nginx-config" -}}
error_log  /dev/stderr warn;
pid        /tmp/nginx.pid;

events {
  worker_connections  1024;
}

http {
  include       /etc/nginx/mime.types;
  default_type  application/octet-stream;

  client_body_temp_path /tmp/client_temp;
  proxy_temp_path       /tmp/proxy_temp_path;
  fastcgi_temp_path     /tmp/fastcgi_temp;
  uwsgi_temp_path       /tmp/uwsgi_temp;
  scgi_temp_path        /tmp/scgi_temp;

  proxy_buffer_size 16k;  # Max total size of response headers.
  # n * m = max response size before spooling to disk. p95 response size should
  # fit comfortably within this in order to avoid performance issues.
  proxy_buffers 24 16k;

  resolver kube-dns.kube-system.svc.cluster.local.;

  server_tokens off;

  sendfile        on;
  keepalive_timeout  65;

  # Set GOVUK-Request-Id if not set
  map $http_govuk_request_id $govuk_request_id {
    default $http_govuk_request_id;
    ''      "$pid-$msec-$remote_addr-$request_length";
  }

  # Map the passed in X-Forwarded-Host if present and default to the server host otherwise.
  map $http_x_forwarded_host $proxy_add_x_forwarded_host {
    default $http_x_forwarded_host;
    ''      $http_host;
  }

  # Default values for response headers. These values are used when the
  # header is not already set on the incoming response.
  # https://serverfault.com/a/598106
  map $upstream_http_strict_transport_security $strict_transport_security {
    "" "max-age=31536000; preload";
  }
  map $upstream_http_permissions_policy $permissions_policy {
    "" "interest-cohort=()";
  }
  map $upstream_http_x_content_type_options $x_content_type_options {
    "" "nosniff";
  }

  log_format json_event escape=json '{'
    '"@timestamp":"$time_iso8601",'
    '"body_bytes_sent":$body_bytes_sent,'
    '"bytes_sent":$bytes_sent,'
    '"govuk_request_id":"$govuk_request_id",'
    '"http_host":"$http_host",'
    '"http_referer":"$http_referer",'
    '"http_user_agent":"$http_user_agent",'
    '"http_x_forwarded_for":"$http_x_forwarded_for",'
    '"http_x_forwarded_host":"$http_x_forwarded_host",'
    '"http_x_forwarded_proto":"$http_x_forwarded_proto",'
    '"http_x_forwarded_port":"$http_x_forwarded_port",'
    '"remote_addr":"$remote_addr",'
    '"remote_user":"$remote_user",'
    '"request_method":"$request_method",'
    '"request_time":$request_time,'
    '"request_uri":"$request_uri",'
    '"sent_http_content_type":"$sent_http_content_type",'
    '"sent_http_location":"$sent_http_location",'
    '"server_protocol":"$server_protocol",'
    '"status":$status,'
    '"upstream_addr":"$upstream_addr",'
    '"upstream_response_time":"$upstream_response_time"'
  '}';

  upstream router {
    server 127.0.0.1:3000;
  }

  server {
    listen 8080;

    proxy_read_timeout 20s;
    proxy_intercept_errors on;

    access_log /dev/stdout json_event;
    error_log /dev/stderr;

    # Where the response header is already set on the incoming response,
    # these are no-ops. https://serverfault.com/a/598106
    add_header Strict-Transport-Security $strict_transport_security;
    add_header Permissions-Policy $permissions_policy;
    add_header X-Content-Type-Options $x_content_type_options always;

    # Hide some internal headers
    proxy_hide_header X-Rack-Cache;
    proxy_hide_header X-Runtime;
    {{- if (or (ne .Values.govukEnvironment "production") (eq .Stack "draft")) }}
    add_header X-Robots-Tag "noindex";
    {{- end }}

    {{- if ne .Stack "draft" }}
    {{- if not (has $.Values.govukEnvironment (list "staging" "production")) }}
    auth_basic "Enter the GOV.UK username/password (not your personal username/password)";
    auth_basic_user_file /etc/nginx/htpasswd/htpasswd;
    {{- end }}
    {{- end }}

    # The directives in this block don't apply when one of the more specific
    # top-level location blocks (see further down) matches.
    location / {
      # Strip cookie headers by default.
      proxy_hide_header  Set-Cookie;
      proxy_set_header   Cookie '';

      proxy_set_header   Host $http_host;
      proxy_set_header   X-Real-IP $remote_addr;
      proxy_set_header   X-Forwarded-Server $host;
      proxy_set_header   X-Forwarded-Host $proxy_add_x_forwarded_host;
      proxy_set_header   X-Forwarded-For $proxy_add_x_forwarded_for;
      proxy_set_header   GOVUK-Request-Id $govuk_request_id;

      # Redirect to trim a (single) trailing slash or dot.
      rewrite ^\/(.+)[/.]$ $scheme://$host/$1 permanent;

      proxy_pass         http://router;
      proxy_redirect     off;
    }

    # Static assets are usually served up by Fastly. Prefixing www-origin.publishing.service.gov.uk onto a page in the live stack
    # will mean the request bypasses Fastly. So in this case the request for static assets has to be proxied to S3 directly
    location /assets {
      proxy_set_header   Authorization "";
      proxy_set_header   Connection "";
      proxy_set_header   X-Real-IP $remote_addr;  # TODO: pass the actual end-client address
      proxy_hide_header  x-amz-id-2;
      proxy_hide_header  x-amz-meta-server-side-encryption;
      proxy_hide_header  x-amz-request-id;
      proxy_hide_header  x-amz-server-side-encryption;
      proxy_hide_header  x-amz-version-id;
      proxy_pass         https://govuk-app-assets-{{ .Values.govukEnvironment }}.s3.eu-west-1.amazonaws.com;

      add_header Cache-Control "max-age=31536000, public, immutable";
    }

    # Allow cookie headers to pass for services that require them.
    # Regex locations are evaluated in the order they appear in this file so first match wins.
    # Ensure that regex patterns don't overlap
    location ~* ^/(email|sign-in\/callback) {
      proxy_set_header   Host $http_host;
      proxy_set_header   X-Real-IP $remote_addr;
      proxy_set_header   X-Forwarded-Server $host;
      proxy_set_header   X-Forwarded-Host $proxy_add_x_forwarded_host;
      proxy_set_header   X-Forwarded-For $proxy_add_x_forwarded_for;
      proxy_set_header   GOVUK-Request-Id $govuk_request_id;

      proxy_redirect     off;
      proxy_pass         http://router;
    }

    # Allow cookie headers to pass
    location ~* ^/apply-for-a-licence/? {
      # Set proxy timeout to 50 seconds as a quick fix for problems
      # where civica QueryPayments calls are taking too long.
      proxy_read_timeout 50s;

      proxy_set_header   Host $http_host;
      proxy_set_header   X-Real-IP $remote_addr;
      proxy_set_header   X-Forwarded-Server $host;
      proxy_set_header   X-Forwarded-Host $proxy_add_x_forwarded_host;
      proxy_set_header   X-Forwarded-For $proxy_add_x_forwarded_for;
      proxy_set_header   GOVUK-Request-Id $govuk_request_id;

      # Allow large uploads to licensify-frontend
      client_max_body_size 50M;

      # Licensify sends custom 500 errors, and we need to send No-Fallback: true
      # to prevent the CDN from falling back to the mirror site.
      # TODO: Licensify custom 500 errors are currently caught by Router and the standard GOV.UK error pages are
      # served up.
      add_header No-Fallback true always;
      add_header Strict-Transport-Security $strict_transport_security;
      add_header Permissions-Policy $permissions_policy;
      add_header X-Content-Type-Options $x_content_type_options always;
      {{- if (or (ne .Values.govukEnvironment "production") (eq .Stack "draft")) }}
      add_header X-Robots-Tag "noindex";
      {{- end }}

      proxy_redirect     off;
      proxy_pass http://router;
    }

    # Endpoint that isn't cached, which is used to assert that an external
    # service can receive a response from GOV.UK origin.
    # It is intended for Pingdom monitoring.
    location = /__canary__ {
      default_type application/json;
      add_header cache-control "max-age=0,no-store,no-cache";
      return 200 '{"message": "Tweet tweet"}\n';
    }

    location = /heroes.txt {
      add_header cache-control "max-age=600,public";
      root /usr/share/nginx/html;
    }

    location = /humans.txt {
      add_header cache-control "max-age=600,public";
      root /usr/share/nginx/html;
    }

    location = /search/opensearch.xml {
      add_header cache-control "max-age=1800,public";
      root /usr/share/nginx/html;
    }

    # Endpoint for liveness and readiness checks of the nginx container.
    location = /readyz {
      return 200 'ok\n';
    }

    location = /robots.txt {
      root /usr/share/nginx/html;
    }

    # 1st-line User Support use this URL in their Zendesk email template.
    location = /static/gov.uk_logotype_crown.png {
      absolute_redirect off;
      return 301 /media/5c810ef4ed915d43e50ce260/gov.uk_logotype_crown.png;
    }

    {{- if ne .Stack "draft" }}

    # Google Search Console (gov.uk) verification files
    # See https://gov-uk.atlassian.net/wiki/spaces/GOVUK/pages/3585441793/Google+Search+Console for ownership of these verification tokens
    location = /googlea6393a390aadfbaa.html {
      add_header Content-Type text/html;
      return 200 'google-site-verification: googlea6393a390aadfbaa.html';
    }

    location = /googlec908b3bc32386239.html {
      add_header Content-Type text/html;
      return 200 'google-site-verification: googlec908b3bc32386239.html';
    }

    # Bing (gov.uk) verification files
    location = /BingSiteAuth.xml {
      add_header Content-Type application/xml;
      return 200 '<?xml version="1.0"?><users><user>66F6ADB7C4481C94247D1E08FA04C6A4</user></users>';
    }

    {{- end }}

    # DWP YouTube Channel Verification
    location = /dla-ending/google6db9c061ce178960.html {
      add_header Content-Type text/html;
      return 200 '';
    }

    # Error response is intercepted from the backend (proxy_intercept_errors)
    # and redirected to error_page which returns the static error pages stored in S3
    charset utf-8;

    {{- range(list 400 401 403 404 405 406 422 429 500 502 503 504) }}
      error_page {{ . }} /{{ . }}.html;
    {{- end }}

    error_page 460 =410 /410.html;

    # Strip any Authorization header from the client, as this will cause
    # S3 to return an error.  We do not use proxy_hide_header here, as
    # that hides response headers sent FROM S3 to the client; whereas we
    # want to unset a request header sent TO S3 by nginx.
    # Remove S3 HTTP headers including those listed in:
    # http://docs.aws.amazon.com/AmazonS3/latest/API/RESTCommonResponseHeaders.html
    # This keeps this HTTP response as similar as possible to the response
    # sent when using Sendfile to serve files from NFS

    {{- range(list 400 401 403 404 405 406 410 422 429 500 502 503 504) }}

      location /{{ . }}.html {
        proxy_pass https://govuk-app-assets-{{ $.Values.govukEnvironment }}.s3.eu-west-1.amazonaws.com/error_pages/{{ . }}.html;
        internal;
        proxy_set_header   Authorization "";
        proxy_set_header   Connection "";
        proxy_set_header   X-Real-IP $remote_addr;  # TODO: pass the actual end-client address
        proxy_hide_header  x-amz-id-2;
        proxy_hide_header  x-amz-meta-server-side-encryption;
        proxy_hide_header  x-amz-request-id;
        proxy_hide_header  x-amz-server-side-encryption;
        proxy_hide_header  x-amz-version-id;

        {{- if eq . 404 }}
          # Set Cache-Control headers on 404 pages since we override those set by apps.
          # So that we dont fall through to the default provided by the CDN.
          add_header Cache-Control "public, max-age=30" always;

          # Required since the `return` directive in an `if` block above
          # interferes with the 304 functionality of Fastly so this disables
          # this Fastly functionality
          proxy_hide_header  ETag;
          proxy_hide_header  Last-Modified;
        {{- end }}
      }
    {{- end }}
  }
}
{{- end -}}
