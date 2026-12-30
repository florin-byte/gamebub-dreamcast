Sega Dreamcast core for the Game Bub, rev4
https://github.com/florin-byte/gamebub-dreamcast

Not run on a rev4 console yet. With the stock firmware (1.1.0 or newer):

1. Make the folder  cores/Retro-Bub.Dreamcast  on the SD card with core.json, files.json, settings.json and
   dreamcast-gamebub_rev4.bit, and put in it two files of your own, with exactly these names:
     dc_boot.bin    the Dreamcast BIOS, 2 MB
     dc_flash.bin   the Dreamcast flash memory, 128 KB
   (With Retro Bub firmware, use the files of the folder  retrobub-firmware/cores/Retro-Bub.Dreamcast  of this
   zip instead: games are then .chd or .cue files as they are, and steps 2 and 3 become "pick the .chd". The
   firmware has to be built from its current sources, https://github.com/florin-byte/retrobub-firmware : the
   released v0.7.0 does not read GD-ROM images yet.)

2. Convert each game on a computer (Python 3 needed). From a CHD:
     chdman extractcd -i "Game.chd" -o "Game.gdi"
     python3 tools/make_dreamcast_image.py "Game.gdi" out
   From a Redump set (a .cue with one .bin per track):
     python3 tools/make_dreamcast_image.py "Game.cue" out
   The folder  out  then holds  Game.bin  (about 1.2 GB) and  Game.gdt  (4 KB).
   Copy BOTH to the card, in the same folder (for example  roms/dreamcast ).

3. On the console: open the Sega Dreamcast core and pick  Game.bin .

What to expect
- The BIOS asks for the date at every start: the stock firmware does not give the core a clock. Press A to go on.
- Saves go to  vmu.sav  in the core's folder (one memory card for all games).
- If the picture is garbled or the console does not start: Settings, "SDRAM phase", try the neighbouring values.
- Windows CE games (Sega Rally 2, Tomb Raider: The Last Revelation and others) do not run yet.
