Sega Dreamcast core for the Game Bub, rev2 - v0.1.0
https://github.com/florin-byte/gamebub-dreamcast

This zip is for rev2 and needs Retro Bub firmware built from its current sources
(https://github.com/florin-byte/retrobub-firmware). The released v0.7.0 does not read GD-ROM images yet.
For rev4 take the other zip, dreamcast-rev4.

Install:
1. Copy cores/Retro-Bub.Dreamcast to the cores folder of your SD card (over the old one, if you have an older
   version; your BIOS, flash and saves stay).
2. Put two files of your own in cores/Retro-Bub.Dreamcast, with exactly these names. Not included:
     dc_boot.bin    the Dreamcast BIOS, 2 MB
     dc_flash.bin   the Dreamcast flash memory, 128 KB
3. Put your games on the card, each as one .chd, or as a .cue with its .bin files in its own folder. Start the
   core and pick the .chd or the .cue.

The saves are in cores/Retro-Bub.Dreamcast/vmu.sav (one memory card for all games).

If a game goes back to the BIOS menu or stops while it loads from a .chd, try it from a .cue: a CHD is read more
slowly, and some games do not wait. The README of the repository has the numbers.

Buttons: A B X Y and Start as they are, the D-pad is also the analog stick, L and R are the triggers.

What works, what does not and the known problems are in the README of the repository.
No games, no BIOS and no flash image are included.
