#!/usr/bin/env gjs
// Persistent UX581GV PGO trainer for freetype2, harfbuzz, and pixman.
// Invoked by ~/src/ux581-hot/rebuild-hot.sh via: LD_PRELOAD=... gjs gfx-bench.js all 80
const GLib = imports.gi.GLib;
const Cairo = imports.cairo;
const Pango = imports.gi.Pango;
const PangoCairo = imports.gi.PangoCairo;

const mode = ARGV[0] || 'all';
const iters = Math.max(10, Math.min(400, parseInt(ARGV[1] || '80', 10) || 80));

const FONTS = [
    'Ubuntu 11',
    'Ubuntu Bold 14',
    'Ubuntu Italic 12',
    'Ubuntu Mono 12',
    'Ubuntu Mono Bold 16',
    'Noto Sans 13',
    'Noto Sans CJK KR 13',
    'Sans 18',
    'Sans Bold 28',
];

const SAMPLES = [
    'UX581GV 4K OLED Wayland — freetype2 / harfbuzz / pixman PGO: fi fl ffi ffl -> != >= <= 0123456789',
    'Съешь же ещё этих мягких французских булок, да выпей чаю · Быстрая коричневая лиса прыгает через ленивую собаку!',
    '다람쥐 헌 쳇바퀴에 타고파 0123456789 — Coffee Lake i7-9750H + UHD 630 + RTX 2060',
    'The quick brown fox jumps over the lazy dog. AV WA Ta To Yo ff fi fl 100% 60.0 FPS 16.67 ms',
];

const surfMain = new Cairo.ImageSurface(Cairo.Format.ARGB32, 1280, 720);
const surfSprite = new Cairo.ImageSurface(Cairo.Format.ARGB32, 256, 256);
const cr = new Cairo.Context(surfMain);
const crS = new Cairo.Context(surfSprite);

// Prepare sprite surface with radial gradient + alpha shapes for pixman compositing
const sprGrad = new Cairo.RadialGradient(96, 96, 12, 128, 128, 128);
sprGrad.addColorStopRGBA(0.0, 1.0, 0.55, 0.15, 0.95);
sprGrad.addColorStopRGBA(0.6, 0.25, 0.45, 0.90, 0.75);
sprGrad.addColorStopRGBA(1.0, 0.05, 0.08, 0.14, 0.0);
crS.setSource(sprGrad);
crS.paint();
crS.setSourceRGBA(0.95, 0.96, 0.98, 0.85);
crS.arc(128, 128, 72, 0, Math.PI * 2);
crS.stroke();

const layout = PangoCairo.create_layout(cr);
layout.set_width(1180 * Pango.SCALE);
layout.set_wrap(Pango.WrapMode.WORD_CHAR);

const doPixman = mode === 'all' || mode === 'pixman';
const doText = mode === 'all' || mode === 'text' || mode === 'freetype2' || mode === 'harfbuzz';

for (let i = 0; i < iters; i++) {
    if (doPixman) {
        // Linear gradient fill + alpha compositing + scaled/rotated surface blit
        const bg = new Cairo.LinearGradient(0, 0, 1280, 720);
        bg.addColorStopRGBA(0.0, 0.08, 0.10, 0.14, 1.0);
        bg.addColorStopRGBA(0.5, 0.16, 0.12, 0.20, 1.0);
        bg.addColorStopRGBA(1.0, 0.06, 0.14, 0.18, 1.0);
        cr.setOperator(Cairo.Operator.SOURCE);
        cr.setSource(bg);
        cr.paint();

        cr.setOperator(Cairo.Operator.OVER);
        for (let k = 0; k < 6; k++) {
            cr.save();
            const px = ((i * 37 + k * 193) % 1000) + 40;
            const py = ((i * 23 + k * 97) % 440) + 40;
            cr.translate(px, py);
            cr.rotate(((i + k) % 36) * 0.08);
            const sc = 0.6 + ((k % 4) * 0.22);
            cr.scale(sc, sc);
            cr.setSourceSurface(surfSprite, -128, -128);
            cr.paintWithAlpha(0.65);
            cr.restore();
        }

        // Translucent rounded pills + arcs (trapezoid/polygon rasterizer in pixman)
        for (let k = 0; k < 8; k++) {
            const rx = ((i * 19 + k * 149) % 1100);
            const ry = ((i * 29 + k * 71) % 620);
            cr.setSourceRGBA(0.95, 0.45 + (k * 0.05), 0.15, 0.35);
            cr.arc(rx + 28, ry + 28, 22 + (k % 5) * 4, 0, Math.PI * 2);
            cr.fill();
        }
    }

    if (doText) {
        cr.setOperator(Cairo.Operator.OVER);
        for (let f = 0; f < 3; f++) {
            const fi = (i + f) % FONTS.length;
            const si = (i + f) % SAMPLES.length;
            layout.set_font_description(Pango.FontDescription.from_string(FONTS[fi]));
            layout.set_alignment(f === 1 ? Pango.Alignment.CENTER : Pango.Alignment.LEFT);
            layout.set_ellipsize(f === 2 ? Pango.EllipsizeMode.END : Pango.EllipsizeMode.NONE);
            if (f === 0) {
                const esc = GLib.markup_escape_text(SAMPLES[si], -1);
                layout.set_markup(
                    `<b>[${i}]</b> <i>${esc}</i> <span foreground="#ff8833">${FONTS[fi]}</span>`,
                    -1
                );
            } else {
                layout.set_text(SAMPLES[si], -1);
            }
            cr.setSourceRGBA(0.94, 0.95, 0.97, 0.92);
            cr.moveTo(40, 48 + f * 210);
            PangoCairo.show_layout(cr, layout);
        }
    }
}

surfSprite.flush();
surfMain.flush();
print(`ux581-gfx-bench: OK (mode=${mode}, iters=${iters})`);
