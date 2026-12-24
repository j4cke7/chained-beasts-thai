<a href="https://store.steampowered.com/app/3569420/Chained_Beasts/"><img src="https://shared.akamai.steamstatic.com/store_item_assets/steam/apps/3569420/library_hero.jpg" alt="Chained Beasts บน Steam" width="100%"></a>

<h1 align="center">Chained Beasts ภาษาไทย | Thai Mod</h1>

<p align="center">ม็อดแปลไทยจากแฟนเกม ใช้แทนภาษา English ในเกม ภาษาอื่นยังเลือกได้<br>
<sub>Fan-made Thai translation mod for Chained Beasts on Steam (Windows). It replaces the English language slot.</sub></p>

## ⬇️ ดาวน์โหลดม็อด

เลือก ZIP ตาม Steam branch ที่ติดตั้งอยู่ (Steam > คลิกขวาที่เกม > Properties > Betas)

- <a href="https://github.com/j4cke7/chained-beasts-thai/releases/download/v1.0.14-build27464573/Chained-Beasts-Thai-replace-en-27464573-v1.0.14.zip">Chained-Beasts-Thai-replace-en-27464573-v1.0.14.zip</a> (1.4 MiB) สำหรับ Steam branch <code>beta</code> build 27464573
- <a href="https://github.com/j4cke7/chained-beasts-thai/releases/download/v1.0.14-build27464573/Chained-Beasts-Thai-replace-en-27542405-v1.0.14.zip">Chained-Beasts-Thai-replace-en-27542405-v1.0.14.zip</a> (1.4 MiB) สำหรับ Steam branch <code>public</code> build 27542405

<p align="center">
<b>รุ่น 1.0.14</b> · อัปเดต 24 ธ.ค. 2569 · ใช้กับ Steam (Windows)<br>
<sub>ใช้ลิงก์ในหน้านี้เท่านั้น ปุ่ม Code สีเขียวของ GitHub ไม่ใช่ไฟล์ม็อด</sub>
</p>

<p align="center">
<a href="#ติดตั้ง">วิธีติดตั้ง</a> · <a href="https://github.com/j4cke7/chained-beasts-thai/releases/tag/v1.0.14-build27464573">มีอะไรใหม่</a> · <a href="https://store.steampowered.com/app/3569420/Chained_Beasts/">หน้าเกมบน Steam</a> · <a href="https://github.com/j4cke7/chained-beasts-thai/issues">แจ้งปัญหา</a> · <a href="https://github.com/j4cke7">ม็อดเกมอื่น</a>
</p>

## ติดตั้ง

1. ปิดเกม แล้วแตกไฟล์ ZIP ทั้งหมดไว้ที่ไหนก็ได้ อย่าเปิด `Install.cmd` จากในไฟล์ ZIP โดยตรง
2. ดับเบิลคลิก `Install.cmd` แล้วรอจนขึ้นว่าเสร็จ ถ้าตัวติดตั้งหาเกมไม่เจอ จะเปิดหน้าต่างให้เลือกโฟลเดอร์เกม มีรุ่นเก่า (1.0.0 ถึง 1.0.13) ติดตั้งอยู่ก็ติดตั้งทับได้เลย ไม่ต้องถอนก่อน
3. เปิดเกม ไปที่ **Settings > Language** แล้วเลือก **English** ข้อความจะเป็นภาษาไทย

## ถอนม็อด

ปิดเกม แล้วดับเบิลคลิก `Uninstall.cmd` ในโฟลเดอร์ที่แตกไว้ จึงควรเก็บโฟลเดอร์นี้ไว้

ติดตั้งและถอนด้วยโฟลเดอร์ของม็อดรุ่นล่าสุดเสมอ ถ้าใช้ Uninstall.cmd ของรุ่นเก่า (1.0.13 ลงไป) มันอาจบอกว่าไม่มีอะไรต้องถอน ทั้งที่เกมยังเป็นภาษาไทย

<details>
<summary><b>ติดตั้งไม่ได้?</b></summary>

- Windows ขึ้นหน้าต่างเตือนตอนเปิด `Install.cmd`: กด **More info** แล้ว **Run anyway** ตัวติดตั้งเป็นสคริปต์ที่อ่านได้ในหัวข้อตรวจไฟล์ด้านล่าง
- ม็อดนี้ทำมาสำหรับเกมบน Steam (Windows) เท่านั้น
- Steam อัปเดตเกมแล้ว: ดับเบิลคลิก `Install.cmd` อีกครั้ง บรรทัดที่เกมเพิ่งเปลี่ยนจะเป็นภาษาอังกฤษ ถ้าข้อความผิดปกติให้ถอนด้วย `Uninstall.cmd` ถ้าติดตั้งไม่ได้ให้รอม็อดรุ่นใหม่
- แจ้งว่าไฟล์เกมถูกแก้ไข: ใน Steam คลิกขวาที่เกม > **Properties > Installed Files > Verify integrity of game files** แล้วติดตั้งใหม่ Verify จะเขียนทับไฟล์ที่มีอยู่ ถ้าม็อดอื่นแก้ไฟล์นี้ไว้ ให้คัดลอกไฟล์ไปเก็บที่อื่นก่อน
- ยังไม่หาย: [แจ้งปัญหา](https://github.com/j4cke7/chained-beasts-thai/issues)

</details>

<details>
<summary><b>ตรวจไฟล์และสัญญาอนุญาต</b></summary>

- ตัวติดตั้งเป็นสคริปต์ PowerShell ที่อ่านได้: [Patch.ps1](source/Patch.ps1)
- SHA-256 ของ `Chained-Beasts-Thai-replace-en-27464573-v1.0.14.zip`: `f58d189eb33f336e4ae118f2b667e473931f4fc7d5bb1ad325db20e7aa5abf65`
- SHA-256 ของ `Chained-Beasts-Thai-replace-en-27542405-v1.0.14.zip`: `2979bd35f25e2e5ba863f25d6c4e6fb8fcf59a9b1fab865dc8873c278c030111`
- [สัญญาอนุญาตฟอนต์](licenses/): Chakra Petch, Kanit, Sarabun ใช้ SIL OFL

</details>

---

<p align="center"><a href="https://github.com/j4cke7"><b>ดูม็อดภาษาไทยของเกมอื่น</b></a></p>

<p align="center"><sub>ม็อดนี้เป็นงานแปลโดยแฟนเกม ไม่มีส่วนเกี่ยวข้องกับผู้พัฒนาหรือผู้จัดจำหน่าย Chained Beasts</sub></p>
