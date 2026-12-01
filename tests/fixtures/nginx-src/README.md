# nginx source fixtures

Cut-down stand-ins for the nginx source files that `brand_patch`
(tools/nginx-build.sh) patches: each header filter has the two
`r->headers_out.server == NULL` tests, and the special response file has the
three `"<hr><center>` tail lines plus the 400/401/403/404/500/502/503/504
page blocks in upstream's shape (`error_page_patch` replaces all but 400),
and `ngx_http_upstream.c` has the intercept function `app404_patch` hooks.
The HTTP/3 header filter is gone with HTTP/3 (1.22.47).  tests/unit/t-nginx-build.sh copies this
tree to a scratch directory and changes counts there to exercise the
refusal and the fallback version choice.  These files are not compiled.
