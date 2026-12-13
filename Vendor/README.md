# LAME MP3 encoder

The source archive contains the unchanged portable encoder files from
[LAME 4.1](https://downloads.sourceforge.net/project/lame/lame/4.1/lame-4.1.tar.gz).
The upstream SHA-256 is `9e429838b6f7d222c1c8b13aba22adf51a3dbb5e85ef835a1a9dc3d17967bb11`.
The app builds the static encoder offline with [build-lame.sh](../scripts/build-lame.sh).
The app bundle includes the [GNU Library GPL](LAME-COPYING.txt).

To regenerate the subset, run these commands from the extracted upstream directory.

```sh
COPYFILE_DISABLE=1 tar czf ../lame-4.1.tar.gz --exclude=mpglib_interface.c \
  include/lame.h libmp3lame/*.[ch] libmp3lame/vector/*.h COPYING LICENSE
cp COPYING ../LAME-COPYING.txt
```
