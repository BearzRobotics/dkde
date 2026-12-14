`book.epub` is a two-chapter EPUB made for the ebook tests (a footnote, links, a picture).
`comic.cbz`, `comic.cbt`, `comic.cb7` and `comic.cbr` are the same three 120x170 pictures in a ZIP, a tar, a 7z and a RAR 5 archive (the RAR, with stored files, written by a short script as no RAR tool was at hand); `story.fb2` is a two-section FictionBook 2 file.

Signed test files, made with pdf-zig 0.9.0's `pdfsign` and a throwaway key and
certificate (made for this, thrown away at once; the private key is not kept).
`signed.pdf` is invisibly signed; `tampered.pdf` has one byte changed inside
what is signed; `appended.pdf` has text added after the signature.
The unsigned file is pdf-zig's own `plain.pdf` test file; the others are it, signed.
signer.der and signer.pem are the certificate of that throwaway key (it lasts 30 days from 2026-12-01, so tests give the time themselves).
