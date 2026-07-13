#!/bin/bash
echo '12345' | sudo -S make clean
rm /home/eason/networkML/src/targets/bmv2/software/model_test/test_environment/*.p4
cp /home/eason/networkML/P4/RF_performance_Iris.p4 /home/eason/networkML/src/targets/bmv2/software/model_test/test_environment/RF_performance_Iris.p4
echo 'h1 python3 /home/eason/networkML/src/test/test_switch_model_bmv2_software.py' | sudo -S make run
