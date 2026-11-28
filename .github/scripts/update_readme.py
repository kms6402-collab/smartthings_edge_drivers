"""README 의 <!-- ST_INSTALL_START --> ~ <!-- ST_INSTALL_END --> 구간을 설치 버튼으로 교체"""
import glob
import re
import sys

url = sys.argv[1].strip()
badge = (
    "[![SmartThings에 설치](https://img.shields.io/badge/SmartThings-"
    "%EB%93%9C%EB%9D%BC%EC%9D%B4%EB%B2%84%20%EC%84%A4%EC%B9%98-15BFFF"
    "?style=for-the-badge&logo=smartthings&logoColor=white)]"
    f"({url})"
)
block = (
    "<!-- ST_INSTALL_START -->\n"
    f"{badge}\n\n"
    f"설치 링크: {url}\n"
    "<!-- ST_INSTALL_END -->"
)
pattern = re.compile(r"<!-- ST_INSTALL_START -->.*?<!-- ST_INSTALL_END -->", re.S)

for path in ["README.md", *glob.glob("*/README.md")]:
    with open(path, encoding="utf-8") as f:
        text = f.read()
    new = pattern.sub(block, text)
    if new != text:
        with open(path, "w", encoding="utf-8") as f:
            f.write(new)
        print(f"updated {path}")
