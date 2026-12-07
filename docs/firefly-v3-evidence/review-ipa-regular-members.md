# IPA file types

## Critical IPA entries must be real files as well as matching bytes

V3 §17 area 25, baseline `d33f4fe`. Followed the ZIP entry metadata into plist, executable, Office template, and native Python pointer validation. ZIP readers expose a symbolic link's stored payload as bytes. The baseline accepted five independently altered archive fixtures that declared link entries but stored the same content as the expected file: the main executable, share extension plist, DOCX template, Pillow framework pointer and Pillow native binary.

Check each critical entry's file type before interpreting its body. Explicit links and special entries fail. Normal ZIP writer outputs, including archives with unspecified Unix file type bits, remain valid. Windows Python 3.13: five negatives failed before the change; all nine IPA test methods passed after it, including the valid archive and the existing negative source or platform claims. This is independent layout validation with synthetic archives, not signature verification, Xcode archive production, free-account installation, or proof of App Group access after signing.
