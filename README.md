@@ -1,41 +1,34 @@
# Low-Latency FPGA-Based Order Book

A proof-of-concept order book for ASX market data, written in VHDL for an AMD/Xilinx Virtex-7. Built for my final year engineering thesis at the University of Technology Sydney.

## Overview

The system receives ASX Trade ITCH messages over 10GbE, stores orders in a cuckoo hashing key-value store, and keeps the total quantity at each price level.

1. **Input:** converts XGMII data from the PCS to AXI-Stream
2. **Parser:** Ethernet, IPv4, UDP, MoldUDP64 and ITCH
3. **CRC32:** runs in parallel with the parser, so messages from bad packets are dropped
4. **Order hashtables:** store orders by order ID and side
5. **Price level storage:** total quantity per price and side
6. **Output:** sends event timestamps back over 10GbE

Supported messages: Add (`A`), Executed (`E`), Replace (`U`) and Delete (`D`).

## Tools

- VHDL-2008
- NVC and GTKWave for simulation
- Python for test inputs, models and the software interface
- Vivado for synthesis, implementation and debugging

## Limitations

- In hardware testing, some packets do not reach the parser. The cause is likely in the XGMII to AXI-Stream module.
- Missed packets are not re-requested.
- Best bid/ask and order book position are not output.
- Price indexing assumes a maximum price of $100.

## Acknowledgements

The order hashtables are heavily inspired by Adam Walker's [Building a Networked Key-Value-Store on an FPGA](https://adamwalker.github.io/Building-FPGA-KVS/).

Special Thanks to my supervisor, Dr Hao Zhang, for providing me the hardware for this project.

## Author

Luke Skjellerup