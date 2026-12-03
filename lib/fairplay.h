/**
 * Copyright (C) 2018 Juho Vähä-Herttua
 * Copyright (C) 2026 Omar Roth
 *
 * This file is part of AirReceiver9.
 * It is distributed under the GNU Lesser General Public License, version 2.1
 * or (at your option) any later version.
 */

#ifndef AIRRECEIVER_FAIRPLAY_H
#define AIRRECEIVER_FAIRPLAY_H

typedef struct fairplay_s fairplay_t;

fairplay_t *fairplay_init(void);
int fairplay_setup(fairplay_t *fp, const unsigned char req[16], unsigned char res[142]);
int fairplay_handshake(fairplay_t *fp, const unsigned char req[164], unsigned char res[32]);
int fairplay_decrypt(fairplay_t *fp, const unsigned char input[72], unsigned char output[16]);
void fairplay_destroy(fairplay_t *fp);

#endif
