`book.epub` is a two-chapter EPUB made for the ebook tests (a footnote, links, a picture).

Signed test files, made with pdf-zig 0.9.0's `pdfsign` and a throwaway key and
certificate (made for this, thrown away at once; the private key is not kept).
`signed.pdf` is invisibly signed; `tampered.pdf` has one byte changed inside
what is signed; `appended.pdf` has text added after the signature.
The unsigned file is pdf-zig's own `plain.pdf` test file; the others are it, signed.
signer.der and signer.pem are the certificate of that throwaway key (it lasts 30 days from 2026-12-01, so tests give the time themselves).
