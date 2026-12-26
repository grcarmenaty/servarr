# 20: What to buy, and when

Prices of **25 December 2026**, new, with Spanish VAT. Memory and SSDs are extremely expensive
right now. **So start with the disks you have and buy the SSDs when they get cheaper, or used.**

## Stage 1: start now, about 400 €

The machine for the NAS is there already, and its disks come out of the nodes: the six 3 TB ones
(docs/19). The cluster runs on the 1 TB disks, four per node. That is enough space, because the media
is on the NAS (docs/00). Hard disks are slow for databases; the part of the NVMe that holds the Ceph
databases makes up for some of it.

| Part | Model | Price | Link |
|---|---|---|---|
| UPS | Salicru SPS 2000 Advance T | 341 € | [Neobyte](https://www.neobyte.es/sai-salicru-sps-2000-advance-t-5552.html), [TodoSAI](https://todosai.com/products/salicru-sps-2000-advance-t-6a0ea000004/) 367 € |
| 10 GbE cables, SFP+ ports | 3 × Textorm DAC 1 m | 54 € | [LDLC](https://www.ldlc.com/es-es/ficha/PB00582627.html) |
| *or* RJ45 ports | 3 × Goobay Cat 6a 2 m | 15 € | [LDLC](https://www.ldlc.com/es-es/ficha/PB00749787.html) |

- The UPS also needs C13-to-C14 cords for the PCs, and a C14 power strip for router and switch. It
  carries about 1,100 W of PC power supplies: fine now, **too little for three P40s at full power.**
- **Check the NAS machine**: six 3.5 inch places with some airflow, six SATA ports next to its system
  SSD, six SATA power plugs, a picture during the installation. Its 32 GB of memory
  are more than enough.
- Plugs from a Molex adapter are fine if they are crimped. Moulded ones have burned.

<details><summary>If you had to buy a NAS: about 720 €</summary>

| Part | Model | Price | Link |
|---|---|---|---|
| NAS: case | Fractal Design Node 804, 8 bays | 130 € | [PcComponentes](https://www.pccomponentes.com/fractal-design-node-804-caja-pc-compacta-con-ventana-usb-30-negra) |
| NAS: mainboard | ASRock B550M Pro4, 6 SATA | 103 € | [PcComponentes](https://www.pccomponentes.com/asrock-b550m-pro4) |
| NAS: processor | AMD Ryzen 5 5600GT, has graphics | 149 € | [Neobyte](https://www.neobyte.es/amd-ryzen-5-5600gt-procesador-am4-20788.html) |
| NAS: memory | PNY 16 GB DDR4-3200 DIMM | 137 € | [PcComponentes](https://www.pccomponentes.com/memoria-ram-pny-performance-16gb-ddr4-3200mhz-cl22-1-20-v-dimm) |
| NAS: system SSD | Kingston NV3 500 GB | 96 € | [PcComponentes](https://www.pccomponentes.com/disco-duro-kingston-nv3-500gb-ssd-m-2-nvme-2280-pcie-4-0-3d-nand) |
| NAS: power supply | be quiet! Pure Power 12 550 W | 75 € | [PcComponentes](https://www.pccomponentes.com/fuente-alimentacion-fuente-de-alimentacion-be-quiet-550w-certificacion-80-plus-gold-pure-power-12-atx-3-1-pcie-5-1-proteccion-avanzada) |
| NAS: sixth power plug | StarTech Molex to SATA | 10 € | [Neobyte](https://www.neobyte.es/startech-molex-a-dual-sata-cable-10730.html) |
| NAS: 6 SATA cables | Lanberg 50 cm, or the ones from the nodes | 21 € | [PcComponentes](https://www.pccomponentes.com/lanberg-cable-sata-iii-6gb-s-50cm-rojo) |

PcComponentes and Neobyte refused a second check of these prices. On this mainboard, put the system
SSD in slot M2_1: the other one switches off two SATA ports. A used Dell PowerEdge T330 with eight
bays, 180 to 250 €, is cheaper.

</details>

## Stage 2: SSDs for the cluster, when the price is right

Nine drives of 1.92 TB, three per node (docs/05, *From hard disks to SSDs*).

| | Each | Nine |
|---|---|---|
| New: [Kingston DC600M](https://www.alternate.es/Kingston/Disco-SSD-DC600ME-SATA-Enterprise-uso-mixto-de-2-5-y-1920-G-Unidad-de-estado-s%C3%B3lido/html/product/1916728) | 1,363 € | **12,267 €** |
| New: [Samsung PM893](https://bixoto.com/es/p/samsung-pm893-1-92-tb-ssd-2-5-sata-3-b168ej8kkm) | 1,728 € | 15,548 € |
| Used, from a dealer: [Intel S4510](https://www.servershop24.de/dell-emc-1-92tb-6g-sata-ssd/a-138174/) | 400 € | 3,600 € |
| Used, private | about 200 € | 1,800 € |

**Do not buy them new at this price.** Used data centre drives are the sensible choice: Ceph keeps
three copies, so one that dies is a nuisance and not a loss.

What to look for:

- **SATA**, not SAS or NVMe. SAS drives look the same and do not fit.
- An enterprise model **with power-loss protection**: Samsung PM863a, PM883, PM893, SM863a, SM883; Intel or
  Solidigm S4510, S4520, S4610, S4620; Kingston DC500M, DC600M. Normal desktop SSDs become slower
  than hard disks under Ceph.
- Ask for the output of `smartctl -x` with the serial number. At least 80% health left.
- **Micron 5100 to 5400** become extremely slow after 65,535 hours, unless the firmware is
  fixed. Only with few hours, or leave them.
- **Intel S4510** and S4610 need the firmware of March 2019 or later.
- Pay only inside the platform (Wallapop, eBay). Never by bank transfer or *PayPal Friends*.
- Test each one with `test-disks.sh` while you can still send it back.

Put three in one node at first, if that is what you find: every node needs the same in the end,
but not on the same day.

## Later: a P40

Per card: a 750 W power supply with two CPU plugs
([be quiet! Pure Power 13 M](https://www.ldlc.com/es-es/ficha/PB00696819.html), 108 €), if yours has only one;
a 120 mm fan ([Arctic P12 Pro](https://www.ldlc.com/es-es/ficha/PB00692225.html), 9 €) and a printed duct. The
card itself exists only used. Read docs/18 before you buy: the case has to take about 35 cm.

## Watching the prices

**GitHub looks every Saturday**, for free, or on Sunday if it was too busy: at used-hardware dealers, new shops, and the offers
on eBay that serverdeals.at collects.

- **The current table**: [`prices/`](../prices). All earlier prices: `prices/history.csv`.
- **It writes to you** in the issue *Price watch* of this repository when something reaches your
  limit, gets at least 10% cheaper, or when the page of a shop has not worked three times in a row. GitHub sends
  that by e-mail or to its app, as set under *Settings → Notifications*.
- **Your limits** and the shops are in [`prices/watch.toml`](../prices/watch.toml). You can edit it on the web
  page of GitHub; it then checks at once.
- **Check now**: *Actions → Price watch → Run workflow*. **Stop**: the same page, *... → Disable workflow*.

It runs from the branch `main` only. Everything it writes is public, like this repository.

What it cannot do: say where an eBay seller is (from outside the EU, add 21% VAT), whether a drive is
healthy, or what shipping costs. Look before you buy.

**Wallapop, Milanuncios, Vinted and Kleinanzeigen** do not want programs, so set alerts there
yourself: search, set the highest price, save the search. Good offers are gone within hours anyway. Good
words: `PM883 1.92TB`, `S4510 1.92TB`, `SSD 1.92TB SATA`, `Dell EMC 3.84TB SATA`, `Tesla P40`.

The limits at the start are 180 € on eBay and 280 € from a dealer for 1.92 TB, and 250 € for a P40.
Analysts expect SSD prices to stay high into spring 2027. Nobody knows. If you find nine good drives
under your limit, buy them.
