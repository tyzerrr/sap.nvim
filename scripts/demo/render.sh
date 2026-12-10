#!/usr/bin/env bash
# README 用のデモ動画（MP4 / GIF / サムネイル JPG）を生成・圧縮する。
# 必要: vhs, ttyd, ffmpeg(libx264), nvim, git, fd
#   例) nix shell nixpkgs#vhs nixpkgs#ttyd nixpkgs#ffmpeg -c scripts/demo/render.sh
set -euo pipefail
cd "$(dirname "$0")/../.."

fps=24
bg=0x1a1b26
tape=${1:-scripts/demo/demo.tape}
out_mp4=${2:-assets/demo.mp4}
out_gif=${out_mp4%.mp4}.gif
out_jpg=${out_mp4%.mp4}.jpg
poster_at=${POSTER_AT:-10}

mkdir -p "$(dirname "$out_mp4")"
rm -rf .demo-frames
vhs "$tape"

size=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=s=x:p=0 .demo-frames/frame-text-00001.png)

# 1. 背景色 -> 文字レイヤー -> カーソルレイヤーを合成し、1280px H.264 で高圧縮 MP4 化
ffmpeg -y -loglevel error \
	-f lavfi -i "color=c=${bg}:s=${size}:r=${fps}" \
	-framerate "$fps" -i .demo-frames/frame-text-%05d.png \
	-framerate "$fps" -i .demo-frames/frame-cursor-%05d.png \
	-filter_complex "[0][1]overlay=shortest=1[t];[t][2]overlay=shortest=1,scale=1280:-2:flags=lanczos,format=yuv420p" \
	-c:v libx264 -preset slow -crf 28 -tune animation -movflags +faststart -an \
	"$out_mp4"

# 2. README でそのまま自動再生できる軽量 GIF（2-pass パレット最適化・10fps・幅 960px・128色）
palette=.demo-frames/palette.png
gif_vf="fps=10,scale=960:-1:flags=lanczos"
ffmpeg -y -loglevel error -i "$out_mp4" -vf "${gif_vf},palettegen=max_colors=128:stats_mode=diff" "$palette"
ffmpeg -y -loglevel error -i "$out_mp4" -i "$palette" \
	-lavfi "${gif_vf}[x];[x][1:v]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle" \
	"$out_gif"

# 3. ポスター用サムネイル JPG
ffmpeg -y -loglevel error -ss "$poster_at" -i "$out_mp4" -frames:v 1 -q:v 3 "$out_jpg"

rm -rf .demo-frames
ls -lh "$out_mp4" "$out_gif" "$out_jpg"
