"""Dynamo feature lab: deploy each feature and its baseline, measure both, plot the difference.

    from dynamolab import Lab
    lab = Lab(model="Qwen/Qwen3-8B")
    lab.run("kv-offload", rounds=5)
    lab.show("kv-offload")

cluster.py      settings, kubectl, deployments, platform add-ons, served models
load.py         streaming requests, reproducible prompts, load patterns
experiments.py  one function per feature: deploy baseline and feature, measure, return a dict
charts.py       one function per feature: draw that dict
lab.py          Lab: checks GPUs and permissions, runs, saves, cleans up, summarises
"""
from .lab import Lab

__all__ = ["Lab"]
