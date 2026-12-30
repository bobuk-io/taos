# /// script
# requires-python = ">=3.11"
# dependencies = ["pillow==12.0.0"]
# ///
"""Generate Windows branding from the canonical TaoS app icon. Run with uv."""
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parent
SOURCE = ROOT.parent / "TaoS/TaoS/Assets.xcassets/AppIcon.appiconset/AppIcon-512@2x.png"
ASSETS = ROOT / "Assets"
source = Image.open(SOURCE).convert("RGBA")


def square(name: str, size: int) -> None:
    source.resize((size, size), Image.Resampling.LANCZOS).save(ASSETS / name)


for name, size in {
    "Square150x150Logo.scale-200.png": 300,
    "Square44x44Logo.scale-200.png": 88,
    "Square44x44Logo.targetsize-24_altform-unplated.png": 24,
    "Square44x44Logo.targetsize-48_altform-lightunplated.png": 48,
    "StoreLogo.png": 50,
    "LockScreenLogo.scale-200.png": 48,
}.items():
    square(name, size)

for name, width, height, icon_size in [
    ("Wide310x150Logo.scale-200.png", 620, 300, 220),
    ("SplashScreen.scale-200.png", 1240, 600, 320),
]:
    image = Image.new("RGBA", (width, height), (0, 0, 0, 0))
    icon = source.resize((icon_size, icon_size), Image.Resampling.LANCZOS)
    image.alpha_composite(icon, ((width - icon_size) // 2, (height - icon_size) // 2))
    image.save(ASSETS / name)

source.save(ASSETS / "AppIcon.ico", sizes=[(n, n) for n in (16, 20, 24, 32, 40, 48, 64, 96, 128, 256)])
