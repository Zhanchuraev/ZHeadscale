# App Intents metadata for the Linux build

`appintents-metadata.py` is the unmodified copy from ZHNotes, adapted there from
[MicYou-Dev/MicYou-iOS](https://github.com/MicYou-Dev/MicYou-iOS/blob/b825dba8c5221abfac19a0af1b4bf3ebec9fa067/Tools/appintents-metadata.py)
at commit `b825dba8c5221abfac19a0af1b4bf3ebec9fa067`. Its license is
GPL-3.0-or-later, included in `LICENSE-GPL-3.0.txt`.

ZHeadscale's build-only adapter `../index-widget-intents.py` uses that generator's
metadata schema and supports seven private, parameterless Live Activity actions.
The two Swift modules have distinct compiler-supplied mangled type names. The
adapter records both names in both indexes. Run the adapter, not the original
ZHNotes script. The Python tools and source paths are not included in the IPA.

This is an unofficial approximation of Xcode 26.6 metadata. Validate actual
locked/unlocked intent dispatch on an iPhone after signing. The generator assumes
the default authentication policy. It does not enforce device authentication.
Use native Xcode extraction for public Shortcuts, entities, or explicit policies.
